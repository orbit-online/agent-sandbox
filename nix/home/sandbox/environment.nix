# What the agent in the sandbox knows about it: its environment doc at the app's environmentPath
# (/etc/claude/environment.md for Claude Desktop), and with memo.enable Home Manager's memo with the sandbox's stores:
# the core's and the app's (lib.nix), and this launcher's, bound at sl.launcherMemo
{
  lib,
  pkgs,
  config,
  hm,
  hmOptions,
  sl,
  launcherName,
  ...
}:
let
  inherit (lib) mkOption types;
  ids = sl.idsOf launcherName;
  # Home Manager's memo, when imported
  memoCfg = hm.programs.agent-memos or { };
  # The environment doc, for the agent's user instructions to import (the user's CLAUDE.md): an import of
  # environmentFile (linked, so it's in the closure), the binds (minus the ro system ones), the features that are on and
  # PATH as configured, then environmentText. claude-env reads `environment:` from the frontmatter. Claude Code, for
  # one, follows imports four hops deep, and ~/.claude reaches this file in three (CLAUDE.md, the account's, the shared
  # one), so environmentFile is the last that loads
  environmentDoc = pkgs.writeText "sandbox-environment.md" (
    ''
      ---
      environment: bwrap
      ---

      @${config.environmentFile}

    ''
    + generated
  );
  # The launcher's binds, features and PATH, as lines of Markdown, for the doc and the launcher's store
  binds =
    lib.concatMapStrings
        (
          b:
          "- `${b.path}` (${
            lib.concatStringsSep ", " (
              [ (if b.rw then "rw" else "ro") ]
              ++ (config.build.environmentBind b).tags
              ++ lib.optional (b.src != b.path) "from `${b.src}`"
            )
          })\n"
        )
        (
          lib.sortOn (b: b.path) (
            lib.mapAttrsToList (path: b: b // { inherit path; }) (
              lib.filterAttrs (
                path: b: b.enable && (config.build.environmentBind (b // { inherit path; })).listed
              ) config.permissions.binds
            )
          )
        )
    + "- `/tmp/claude-<uid>` (rw, from `${ids.scratchpad}`): Claude Code's temp dir with the session scratchpads\n"
    + lib.concatMapStrings (d: "- `${d}` (dev, if present)\n") config.build.devices;
  features = lib.concatMapStrings (
    f: "- `${f.name}`: ${f.description}${lib.optionalString (f.note != "") ". ${f.note}"}\n"
  ) config.build.features;
  path = ''
    ${lib.concatMapStrings (d: "`${d}`, then ") config.extraPath}the packages
    ${lib.concatMapStringsSep ", " lib.getName (sl.sandboxPackagesOf config)}.
  '';
  # What the doc says of this launcher (binds, features, PATH, environmentText), without the frontmatter or the import
  generated = ''
    ## Binds

    ${binds}
    ${lib.optionalString (features != "") ''
      ## Features

      Turned on in the configuration of the launcher. What each adds is among the binds above and the rest of this file.

      ${features}
    ''}## PATH

    ${path}${config.environmentText}
  '';
  # The launcher's memo store, bound in its sandbox alone: it types, documents and injects the container and the app,
  # which the core's and the app's memos filter on, so none of them loads on the host. The other stores leave both
  # names to it: memo takes an injected attribute, and documents a name, from the stores that type it
  memo = name: filter: text: ''
    -- ${name}/pragmas --
    filter=${filter}
    -- ${name}/instructions --
    ${text}
  '';
  launcherStore = pkgs.writeText "agent-sandbox-launcher${ids.suffix}.memo" (
    ''
      What the launcher of this sandbox adds to the core's and the app's stores: its binds, features and PATH.
      -- store/properties --
      version=1.0
      name=agent-sandbox/launcher
      description=The binds, features and PATH of the launcher of the sandbox you run in.
      -- store/types --
      environment.container=string
      environment.app=string
      topic=string
      component=string
      -- store/docs --
      environment.container # The container or sandbox the agent runs in
      environment.container=agent-sandbox # The agent sandbox, a bubblewrap sandbox on NixOS
      environment.app # The app whose sandbox the agent runs in
      environment.app=${sl.app.name} # ${sl.app.description}
      -- store/values/static --
      environment.container=agent-sandbox
      environment.app=${sl.app.name}
    ''
    + memo "launcher-binds" "topic=agent-sandbox component=binds environment.container=agent-sandbox" binds
    + lib.optionalString (features != "") (
      memo "launcher-features" "topic=agent-sandbox component=binds environment.container=agent-sandbox" (
        "Turned on in the configuration of the launcher; what each adds is among its binds.\n\n" + features
      )
    )
    + memo "launcher-path" "topic=agent-sandbox component=tools environment.container=agent-sandbox" ("The launcher's PATH: " + path)
    + lib.optionalString (config.environmentText != "") (
      memo "launcher-notes" "session.phase=start environment.container=agent-sandbox" config.environmentText
    )
  );
in
{
  options = {
    environmentFile = mkOption {
      type = types.path;
      default = "${sl.environment}/${lib.optionalString config.memo.enable "core-"}environment.md";
      defaultText = lib.literalMD "`environment.md`, rendered from the memo stores, with `memo.enable` only the memos every session gets";
      description = "What the agent in the sandbox knows about it, imported by the sandbox's environment doc (`${sl.app.environmentPath}`). Replace it to describe a consumer's own setup.";
    };
    memo.enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Give the sandbox Home Manager's memo (`programs.agent-memos`): its package on PATH and its config. The
        sandbox's stores go in that config right after the embedded stores: the core's and the app's, which hold
        what the agent knows of the sandbox, and the launcher's, bound in its sandbox alone, which adds its binds,
        features and PATH and injects `environment.container` and `environment.app`. The others' memos filter on those, so on
        the host, where the launcher's store isn't, none of them loads. `environmentFile` is then only the memos
        every session gets, for agents that read a file.
      '';
    };
    environmentText = mkOption {
      type = types.lines;
      default = "";
      description = "Appended to the sandbox's environment doc (`${sl.app.environmentPath}`), which the agent loads every session: per-user notes, `@` imports and read-when triggers. With `memo.enable` also a memo of the launcher's store that every session gets.";
    };
  };

  # The doc, whole and in its parts, for an app that binds it somewhere else too or feeds an agent that doesn't follow
  # `@` imports: `doc` the file bound at the app's environmentPath, `file` the static part it imports (environmentFile),
  # `generated` this launcher's part, as text
  options.build.environment = mkOption {
    type = types.attrsOf types.anything;
    internal = true;
    readOnly = true;
    default = {
      store = launcherStore;
      doc = environmentDoc;
      file = config.environmentFile;
      inherit generated;
    };
  };

  config = {
    build.fhsBwrapArgs = [
      "--ro-bind ${environmentDoc} ${sl.app.environmentPath}"
    ]
    ++ lib.optional config.memo.enable "--ro-bind ${launcherStore} ${sl.launcherMemo}";
    path = lib.mkIf config.memo.enable (lib.mkOptionDefault [ memoCfg.package ]);
    files = lib.mkIf config.memo.enable {
      "${hm.home.homeDirectory}/.config/agent-memos/config.yaml".source = memoCfg.configFile;
    };
    build.assertions = lib.optional config.memo.enable {
      assertion = hmOptions ? programs.agent-memos.package && memoCfg.enable;
      message = "${ids.opt}memo.enable needs Home Manager's memo: import agent-memos' module and set programs.agent-memos.enable";
    };
  };
}
