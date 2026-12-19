# What the permissions broker would refuse at its start, caught at eval
{
  lib,
  config,
  sl,
  launcherName,
  ...
}:
let
  ids = sl.idsOf launcherName;
  opt = "${ids.opt}permissions.grants";
  # The broker reads these alone: another keyword (const, minLength, a misspelt maxlength) restricts nothing, so the
  # argument would take more than its declaration says
  schemaKeys = [
    "type"
    "description"
    "opaque"
    "multiline"
    "maxLength"
    "pattern"
    "enum"
    "minimum"
    "maximum"
    "items"
    "maxItems"
    "instances"
  ];
  schemaTypes = [
    "string"
    "boolean"
    "integer"
    "number"
    "array"
  ];
  unknownKeys =
    a:
    if !lib.isAttrs a then
      [ "(not an object)" ]
    else
      lib.filter (k: !lib.elem k schemaKeys) (lib.attrNames a)
      ++ lib.optional (!lib.elem (a.type or null) schemaTypes) "type"
      ++ lib.optionals (a ? items) (map (k: "items.${k}") (unknownKeys a.items));
  unknownIn =
    args: lib.concatLists (lib.mapAttrsToList (n: a: map (k: "${n}.${k}") (unknownKeys a)) args);
  unknownMessage =
    args:
    "a schema of the broker's has a type of ${lib.concatStringsSep ", " schemaTypes} and of keywords ${lib.concatStringsSep ", " schemaKeys} alone, any other it would ignore; not ${lib.concatStringsSep ", " (unknownIn args)}";
  globOk =
    a:
    lib.isString (a.instances or null)
    && lib.length (lib.splitString "*" a.instances) == 2
    && builtins.match ".*[?[].*" a.instances == null
    && a.type or "" == "string";
  # A pattern is left to the broker. 200 characters is its cap on a parameter without maxLength
  valueOk =
    a: v:
    let
      type = a.type or "";
    in
    (
      if type == "string" then
        lib.isString v
        && builtins.match ".*[[:cntrl:]].*" v == null
        && sl.utf8Length v <= lib.min 200 (a.maxLength or 200)
      else if type == "boolean" then
        lib.isBool v
      else if type == "integer" then
        lib.isInt v
      else if type == "number" then
        lib.isInt v || lib.isFloat v
      else
        false
    )
    && (
      lib.elem type [
        "integer"
        "number"
      ]
      -> (a ? minimum -> v >= a.minimum) && (a ? maximum -> v <= a.maximum)
    )
    && (a ? enum -> lib.elem v a.enum);
  grants = lib.filterAttrs (_: g: g.enable) config.permissions.grants;
  same =
    g:
    lib.attrNames (lib.filterAttrs (_: o: o.capability == g.capability && o.params == g.params) grants);
  folderOk =
    path:
    let
      segs = lib.tail (lib.splitString "/" path);
    in
    lib.hasPrefix "/" path
    && (path == "/" || lib.all (s: !lib.elem s [ "" "." ".." ]) segs)
    && lib.length (lib.splitString "*" path) <= 2
    && builtins.match ".*[?[].*" path == null;
in
{
  build.assertions =
    lib.mapAttrsToList (path: _: {
      assertion = folderOk path;
      message = "${ids.opt}permissions.folders.\"${path}\": a clean absolute path with at most one * and no ? or [";
    }) (lib.filterAttrs (_: f: f.enable) config.permissions.folders)
    ++ lib.optional (grants != { }) {
      assertion = config.permissions.broker.enable;
      message = "${opt} needs permissions.broker.enable";
    }
    ++ lib.concatLists (
      lib.mapAttrsToList (
        name: g:
        let
          gopt = "${opt}.${name}";
          declared =
            config.permissions.commands.${g.capability} or config.permissions.sockets.${g.capability} or null;
          bounding = if declared == null then { } else declared.bounding;
          params = if lib.isAttrs g.params then g.params else { };
          undeclared = lib.filter (k: !(bounding ? ${k})) (lib.attrNames params);
          badValues = lib.filter (k: bounding ? ${k} && !valueOk bounding.${k} params.${k}) (
            lib.attrNames params
          );
        in
        if g.capability == "folders/folder" then
          [
            {
              assertion = false;
              message = "${gopt}: folders get no standing grants, a folder that should always be there is a bind (permissions.mounts)";
            }
          ]
        else if g.capability == "port" && !config.permissions.network.enable then
          [
            {
              assertion = false;
              message = "${gopt}: no port grants with permissions.network.enable off, the sandbox has no network";
            }
          ]
        else if g.capability == "port" then
          [
            {
              assertion =
                lib.isAttrs g.params
                &&
                  lib.attrNames g.params == [
                    "port"
                    "protocol"
                  ]
                && lib.elem g.params.protocol [
                  "tcp"
                  "udp"
                ]
                && lib.isInt g.params.port
                && g.params.port >= 1
                && g.params.port <= 65535;
              message = "${gopt}: the params of a port grant are protocol (tcp or udp) and port (1 to 65535)";
            }
          ]
        else if config.permissions.sockets.${g.capability}.grantedBy or null != null then
          [
            {
              assertion = false;
              message = "${gopt}: ${g.capability} comes with grants of ${
                config.permissions.sockets.${g.capability}.grantedBy
              }, make that one standing";
            }
          ]
        else
          [
            {
              assertion = declared != null;
              message = "${gopt}: no capability ${g.capability} in permissions.commands or permissions.sockets";
            }
            {
              assertion = declared == null || lib.isAttrs g.params && undeclared == [ ] && badValues == [ ];
              message = "${gopt}: the params of a ${g.capability} grant are values of its bounding arguments (${lib.concatStringsSep ", " (lib.attrNames bounding)}), each one its schema takes, not ${
                lib.concatStringsSep ", " (
                  if lib.isAttrs g.params then undeclared ++ badValues else [ (builtins.toJSON g.params) ]
                )
              }";
            }
          ]
      ) grants
    )
    ++ lib.concatLists (
      lib.mapAttrsToList (
        name: g:
        lib.optional (lib.length (same g) > 1 && lib.head (same g) == name) {
          assertion = false;
          message = "${opt}: ${lib.concatStringsSep ", " (same g)} are the same grant, ${g.capability} ${builtins.toJSON g.params}, which the broker takes only once";
        }
      ) grants
    )
    ++ [
      {
        assertion = !(config.permissions.commands ? port || config.permissions.sockets ? port);
        message = "${ids.opt}permissions: port is a capability built into the broker, not a host command or host socket name";
      }
    ]
    ++ lib.concatLists (
      lib.mapAttrsToList (
        sname: sock:
        let
          sopt = "${ids.opt}permissions.sockets.${sname}";
          args = lib.attrValues sock.bounding;
          globbed =
            sock.path == null
            && lib.length args == 1
            && (lib.head args).type or "" == "string"
            && (lib.head args).description or "" != ""
            && (lib.head args) ? instances;
          where = lib.replaceStrings [ "\${XDG_RUNTIME_DIR}" ] [ "$XDG_RUNTIME_DIR" ] (
            if sock.path != null then
              sock.path
            else if args == [ ] then
              ""
            else
              (lib.head args).instances or ""
          );
          segs = lib.splitString "/" where;
          # No variable past a leading $XDG_RUNTIME_DIR or ~: the broker would expand it from its environment and
          # check what comes of it, which eval can't
          normal =
            segs != [ "" ]
            && segs != [ "~" ]
            && lib.elem (lib.head segs) [
              ""
              "$XDG_RUNTIME_DIR"
              "~"
            ]
            && !lib.any (
              seg:
              lib.elem seg [
                ""
                "."
                ".."
              ]
              || lib.hasInfix "$" seg
            ) (lib.tail segs);
          runtimes = [
            [ "\\$XDG_RUNTIME_DIR" ]
            [
              ""
              "run"
              "user"
              "[^/]+"
            ]
          ];
          own = [
            "bus"
            "systemd"
            "at-spi"
            "\\.dbus-proxy"
            "dbus-.*"
            sl.runtimeDir
            "\\.flatpak"
            "nixpak-.*"
          ];
          roots = [
            [
              ""
              "proc"
            ]
            [
              ""
              "run"
              "dbus"
            ]
            [
              ""
              "var"
              "run"
            ]
          ]
          ++ lib.concatMap (rt: map (o: rt ++ [ o ]) own) runtimes;
          starAt = lib.findFirst (i: lib.hasInfix "*" (lib.elemAt segs i)) (lib.length segs) (
            lib.range 0 (lib.length segs - 1)
          );
          literal = lib.take starAt segs;
          matches =
            p: root:
            lib.all (i: builtins.match (lib.elemAt root i) (lib.elemAt p i) != null) (
              lib.range 0 (lib.length root - 1)
            );
          beneath = p: root: lib.length p >= lib.length root && matches p root;
          within =
            root: lib.length literal < lib.length root && matches literal (lib.take (lib.length literal) root);
          refused =
            !normal
            || lib.any (root: beneath literal root || within root) roots
            || lib.any (
              rt: lib.length literal <= lib.length rt && matches literal (lib.take (lib.length literal) rt)
            ) runtimes;
        in
        [
          {
            assertion =
              builtins.match "[A-Za-z0-9-]+" sname != null
              && lib.stringLength sname <= 80
              && !(config.permissions.commands ? ${sname})
              && (sock.path != null && sock.bounding == { } || globbed);
            message = "${sopt}: a name of at most 80 letters, digits and - that no host commands have, and a path or one described string bounding argument with instances";
          }
          {
            assertion = !refused;
            message = "${sopt}: ${where} is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets";
          }
          {
            assertion = sock.description != "";
            message = "${sopt}: a description, which the consent names";
          }
          {
            assertion =
              sock.path != null || args == [ ] || !((lib.head args) ? instances) || globOk (lib.head args);
            message = "${sopt}: instances is a glob with one * and no ? or [, on a string";
          }
          {
            assertion = unknownIn sock.bounding == [ ];
            message = "${sopt}: ${unknownMessage sock.bounding}";
          }
          {
            assertion =
              sock.grantedBy == null
              ||
                config.permissions.commands ? ${sock.grantedBy}
                &&
                  lib.sort lib.lessThan (lib.attrNames config.permissions.commands.${sock.grantedBy}.bounding)
                  == lib.sort lib.lessThan (lib.attrNames sock.bounding);
            message = "${sopt}: grantedBy names a capability of permissions.commands whose bounding arguments are the socket's, by name";
          }
        ]
      ) config.permissions.sockets
    )
    ++ lib.concatLists (
      lib.mapAttrsToList (
        cname: c:
        let
          copt = "${ids.opt}permissions.commands.${cname}";
          named = n: builtins.match "[A-Za-z0-9-]+" n != null;
          described = args: lib.all (a: a.description or "" != "") (lib.attrValues args);
          reserved =
            args:
            lib.any (n: args ? ${n}) [
              "reason"
              "lease"
            ];
          phrase =
            p:
            builtins.match "[[:space:]]*" p == null
            && builtins.match ".*[[:cntrl:]].*" p == null
            && sl.utf8Length p <= 80;
        in
        [
          {
            assertion = named cname && c.commands != { };
            message = "${copt}: a name of letters, digits and -, and at least one command";
          }
          {
            assertion = phrase c.consent.title;
            message = "${copt}: consent.title, for the user, one line of at most 80 characters";
          }
          {
            assertion =
              described c.bounding
              && !reserved c.bounding
              && lib.all (a: a.type or "" != "array" && !(a.multiline or false)) (lib.attrValues c.bounding);
            message = "${copt}: every bounding argument needs a description, none may be named reason or lease, and none may be an array or multiline";
          }
          {
            assertion =
              let
                globs = lib.filter (a: a ? instances) (lib.attrValues c.bounding);
              in
              lib.length globs <= 1 && lib.all globOk globs;
            message = "${copt}: at most one bounding argument with instances, a glob with one * and no ? or [, on a string";
          }
          {
            assertion = unknownIn c.bounding == [ ];
            message = "${copt}: ${unknownMessage c.bounding}";
          }
        ]
        ++ lib.mapAttrsToList (n: cmd: {
          assertion =
            cmd.description != ""
            && cmd.run != [ ]
            && !lib.any (a: a ? instances) (lib.attrValues cmd.arguments);
          message = "${copt}.commands.${n}: a description, what it runs (run), and instances on bounding arguments only";
        }) c.commands
        ++ lib.mapAttrsToList (n: cmd: {
          assertion = unknownIn cmd.arguments == [ ];
          message = "${copt}.commands.${n}: ${unknownMessage cmd.arguments}";
        }) c.commands
        ++ lib.mapAttrsToList (n: cmd: {
          assertion = phrase cmd.consent;
          message = "${copt}.commands.${n}: consent, for the user, one line of at most 80 characters";
        }) c.commands
        ++ lib.mapAttrsToList (n: cmd: {
          assertion =
            named n
            && lib.stringLength "${cname}_${n}" <= 64
            && described cmd.arguments
            && !reserved cmd.arguments
            && lib.all (a: !(c.bounding ? ${a})) (lib.attrNames cmd.arguments)
            && (cmd.result == "text" || lib.hasPrefix "image/" cmd.result);
          message = "${copt}.commands.${n}: a name of letters, digits and - (${cname}_${n} at most 64 characters), every argument described, none named reason, lease or as a bounding one, and a result of text or image/*";
        }) c.commands
      ) config.permissions.commands
    );
}
