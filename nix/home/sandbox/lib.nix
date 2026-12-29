{
  inputs,
  pkgs,
  lib,
  hm,
  hmOptions,
  osConfig,
  app,
}:
let
  cfg = hm.agent-sandbox.${app.name};
  packages = inputs.self.packages.${pkgs.stdenv.hostPlatform.system};
in
rec {
  inherit packages app;
  # Each script names its vars at its top with `: "${VAR:?}"`, so a missing one stops it before it runs
  script =
    file:
    {
      name ? lib.removeSuffix ".sh" file,
      vars ? { },
      prelude ? "",
      runtimeInputs ? [ ],
      dir ? ./.,
    }:
    pkgs.writeShellApplication {
      inherit name runtimeInputs;
      text =
        lib.concatLines (lib.mapAttrsToList (n: v: "readonly ${n}=${lib.escapeShellArg v}") vars)
        + prelude
        + builtins.readFile (dir + "/${file}");
    };

  xdgOpen = script "xdg-open.sh" { runtimeInputs = [ pkgs.glib ]; };
  # For a package that calls buildFHSEnv itself and takes it as an override argument
  fhsAppOf =
    lcfg: package:
    package.override (prev: {
      buildFHSEnv = args: (prev.buildFHSEnv.override { bubblewrap = bwrapFhs; }) (lcfg.build.fhsEnvArgs args);
    });
  fhsEnvOf = lcfg: args: (pkgs.buildFHSEnv.override { bubblewrap = bwrapFhs; }) (lcfg.build.fhsEnvArgs args);
  homeOf = lcfg: lib.removeSuffix "/" lcfg.permissions.mounts.${lcfg.user.home}.src;
  # A read-only bind holds files of the host, which the state script leaves alone
  hostBindOf =
    lcfg: rel:
    let
      b = lcfg.permissions.mounts."${lcfg.user.home}/${rel}" or null;
    in
    if b != null && b.enable && b.type == "bind" && b.rw then b.src else null;
  boundHomeDirsOf = lcfg: rels: lib.filter (d: d != null) (map (hostBindOf lcfg) rels);
  hostPathOf =
    lcfg: rel:
    let
      bound = hostBindOf lcfg rel;
    in
    if bound != null then bound else "${homeOf lcfg}/${rel}";
  keepInHome =
    lcfg: launcherName: rels: bind: {
      permissions.mounts = lib.mkIf (launcherName == null) (
        lib.listToAttrs (
          map (
            r:
            lib.nameValuePair "${lcfg.user.home}/${r}" (
              {
                src = lib.mkDefault "${hm.home.homeDirectory}/${r}";
                rw = true;
              }
              // bind
            )
          ) rels
        )
      );
      build.homeDirs = boundHomeDirsOf lcfg rels;
    };
  # The nix of the host, so the store database of the sandbox is never migrated to a schema one side can't read.
  # .out: the man output is a symlink store path, which nixpak can't bind
  sandboxPackagesOf =
    lcfg:
    lcfg.path
    ++ lcfg.build.pathPackages
    ++ [
      osConfig.nix.package.out
      # Ahead of the systemd-minimal of the FHS env, which reads no compressed journal and has no user units
      osConfig.systemd.package
    ];
  searchPathOf =
    lcfg:
    lib.concatStringsSep ":" (
      lcfg.extraPath
      ++ [
        (lib.makeBinPath (sandboxPackagesOf lcfg))
        osConfig.security.wrapperDir
        "/run/current-system/sw/bin"
      ]
    );

  readyLine = "agent-sandbox: ready";
  # An app exits with it to be relaunched: the app unit restarts, and with it the whole sandbox, as a relaunch inside
  # it couldn't get the pid of the app back. EX_TEMPFAIL
  relaunchStatus = 75;

  names = [ null ] ++ lib.attrNames cfg.launchers;
  suffixOf = name: lib.optionalString (name != null) "-${name}";
  sandboxOf = name: "${app.name}${suffixOf name}";
  allSandboxes = hm.agent-sandbox.sandboxes;
  runtimeDir = "agent-sandbox";
  # The longest sandbox name whose sandboxSockets fit 107 bytes and the NUL. The app ID, the slice and the state dir
  # allow more; the netkit device name hashes it. The Go tests of the launcher and the broker and internal/caller hold
  # the same number, and the eval tests check they agree
  sandboxNameMax = 47;
  launcherNameMax = sandboxNameMax - lib.stringLength app.name - 1;
  # With a 10-digit uid. systemd-journald@.service requires its varlink socket, which systemd refuses past 107 bytes
  sandboxSockets =
    name:
    let
      ids = idsOf name;
      runtime = "/run/user/4294967294/${runtimeDir}";
    in
    [
      "${runtime}/${ids.appUnit}.warn"
      "${runtime}/${ids.permissions}-control.sock"
      "${runtime}/${ids.permissions}/request.sock"
      "/run/systemd/journal.${ids.sandboxJournal}/io.systemd.journal"
    ];
  stateRoot = "${hm.xdg.dataHome}/${runtimeDir}";
  stateDirOf = name: "${stateRoot}/${sandboxOf name}";
  # A - in a slice name nests it in the slice before it: escaped, every launcher has a slice beside app.slice
  sliceOf = name: "${lib.replaceStrings [ "-" ] [ "\\x2d" ] (sandboxOf name)}.slice";
  # One per sandbox of any app: their tray items, named by the pid, share the session bus
  appPidOf = name: 100 + lib.lists.findFirstIndex (s: s.sandbox == sandboxOf name) null allSandboxes;
  # The app ID names the .desktop file and every window, the Permissions window included: gnome-shell drops a portal
  # notification unless <app ID>.desktop exists. The default launcher keeps the app ID of upstream
  idsOf =
    name:
    let
      stateDir = stateDirOf name;
      sandbox = sandboxOf name;
      appId = "${app.appId}${lib.optionalString (name != null) ".${name}"}";
    in
    {
      inherit
        name
        appId
        stateDir
        sandbox
        ;
      suffix = suffixOf name;
      desktopFile = "${appId}.desktop";
      appPid = appPidOf name;
      slice = sliceOf name;
      appUnit = "${sandbox}-app.service";
      unitPrefix = sandbox;
      # _ is in no sandbox name
      journal = sandbox;
      sandboxJournal = "${sandbox}_sandbox";
      permissions = "${sandbox}-permissions";
      displayName = "${app.displayName}${lib.optionalString (name != null) " (${name})"}";
      home = "${stateDir}/home";
      etc = "${stateDir}/etc";
      opt = "agent-sandbox.${app.name}: ${lib.optionalString (name != null) "launchers.${name}."}";
    };

  # For the docs: the attach fills in the uid at launch
  shownPath = lib.replaceStrings [ "{uid}" ] [ "<uid>" ];

  timer =
    name: frequency:
    lib.optionalAttrs (frequency != null) {
      "${name}.timer" = ''
        [Timer]
        OnCalendar=${frequency}
        Persistent=true
      '';
    };
  frequencyOption =
    default: what:
    lib.mkOption {
      # Written into the unit as it is
      type = lib.types.nullOr (lib.types.strMatching "[^\n]+");
      inherit default;
      example = "Mon *-*-* 04:00";
      description = ''
        ${what}, as `OnCalendar=` of its timer in systemd --user of the sandbox (systemd.time(7)), which the build
        checks with `systemd-analyze calendar`. A run missed while the sandbox wasn't running comes at its next start.
        `null` leaves the timer out.
      '';
    };

  bwrapOf =
    args:
    pkgs.writeShellApplication {
      name = "bwrap";
      text = "exec ${lib.getExe packages.launcher} bwrap --bwrap=${lib.getExe' pkgs.bubblewrap "bwrap"} ${lib.escapeShellArgs args} -- \"$@\"\n";
    };
  bwrapFhs = bwrapOf [
    "--mode=parent"
    "--newuidmap=${lib.getExe' packages.subid-broker "newuidmap"}"
    "--newgidmap=${lib.getExe' packages.subid-broker "newgidmap"}"
    "--permissions-broker=${lib.getExe packages.permissions-broker}"
    "--hold=${lib.getExe' packages.subid-broker "sandbox-hold"}"
  ];

  nixRoot = "/nix-root";
  nixConf = pkgs.writeTextDir "nix.conf" ''
    experimental-features = nix-command flakes
    # Nix's default is one build at a time
    max-jobs = auto
    substituters = https://cache.nixos.org/
    trusted-public-keys = cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=
  '';
  mcpServerType = hmOptions.programs.mcp.servers.type.nestedTypes.elemType;
  environment = facts: pkgs.runCommand "${app.name}-environment" {
    nativeBuildInputs = [ pkgs.gawk ];
    APP_SRC = app.environment;
    CORE_SRC = ./environment.memo;
    CAPABILITIES = lib.concatStringsSep " " facts;
    APP = app.name;
    APP_ID = app.appId;
  } "source ${./environment-render.sh}";
  memoDir = "/etc/agent-sandbox";
  environmentPath = "${memoDir}/environment.md";
  feature = {
    options = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Turn the feature on.";
      };
      description = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "What the feature gives the sandbox, in one line. The Permissions window and the environment doc of the sandbox show it to the user and the agent while the feature is on. Required for a feature that is on.";
      };
      note = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "What to know before turning the feature on, in one line: what it exposes, what it changes. Shown with the description.";
      };
      permissions = lib.mkOption {
        type = lib.mkOptionType {
          name = "permissions";
          description = "definitions of `permissions` options";
          descriptionClass = "noun";
          merge = _: defs: lib.mkMerge (map (d: d.value) defs);
        };
        default = { };
        example = lib.literalExpression ''{ devices."/dev/kvm" = { }; }'';
        description = "Definitions of the `permissions` options of the launcher, merged into them while the feature is on. The checks on those options cover what it adds, and an entry it adds is overridden like any other.";
      };
    };
  };
  holds = a: b: a == b || lib.hasPrefix "${lib.removeSuffix "/" a}/" b;
  # One spelling per path: the checks on paths compare them as written
  cleanPath =
    p:
    p == "/"
    ||
      lib.hasPrefix "/" p
      && !lib.any (
        seg:
        lib.elem seg [
          ""
          "."
          ".."
        ]
      ) (lib.tail (lib.splitString "/" p));
  # Runes, as the broker counts them: the bytes but the continuation bytes (0x80-0xBF). A Nix string can't spell a lone
  # byte, so each is the second byte of the encoding of one of U+0080-U+00BF
  utf8Length =
    let
      continuation = map (i: builtins.substring 1 1 (builtins.fromJSON ''"\u00${lib.toHexString i}"'')) (
        lib.range 128 191
      );
    in
    s: lib.length (lib.filter (b: !(lib.elem b continuation)) (lib.stringToCharacters s));
  byDepth =
    attrs:
    lib.sortOn (b: lib.stringLength b.path) (
      lib.mapAttrsToList (path: b: b // { inherit path; }) (lib.filterAttrs (_: b: b.enable) attrs)
    );
}
