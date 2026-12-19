{
  lib,
  pkgs,
  config,
  options,
  sl,
  launcherName,
  ...
}:
let
  inherit (lib) mkOption types;
  ids = sl.idsOf launcherName;
  environmentDoc = pkgs.writeText "sandbox-environment.md" (
    ''
      ---
      environment: bwrap
      ---

      @${config.environmentFile}

    ''
    + generated
  );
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
  generated = ''
    ## Binds

    ${binds}
    ${lib.optionalString (features != "") ''
      ## Features

      On for this launcher. What each adds is among the binds above and the rest of this file.

      ${features}
    ''}## PATH

    ${path}${config.environmentText}
  '';
  memo = name: filter: text: ''
    -- ${name}/pragmas --
    filter=${filter}
    -- ${name}/instructions --
    ${text}
  '';
  # Types, documents and injects environment.container and environment.app for the memos of all three stores: memo
  # takes an injected attribute, and documents a name, only from a store that types it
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
      -- store/docs --
      environment.container # The container or sandbox the agent runs in
      environment.container=agent-sandbox # The agent sandbox, a bubblewrap sandbox on NixOS
      environment.app # The app whose sandbox the agent runs in
      environment.app=${sl.app.name} # ${sl.app.description}
      -- store/values/static --
      environment.container=agent-sandbox
      environment.app=${sl.app.name}
    ''
    + memo "launcher-binds" "topic=agent-sandbox component=filesystem environment.container=agent-sandbox" binds
    + lib.optionalString (features != "") (
      memo "launcher-features" "topic=agent-sandbox component=filesystem environment.container=agent-sandbox" (
        "On for this launcher; what each adds is among its binds and in the other memos of the sandbox.\n\n" + features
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
      default = "${sl.environment}/environment.md";
      defaultText = lib.literalMD "`environment.md`, rendered from the memo stores";
      description = "What the agent in the sandbox knows about it, imported by the environment doc of the sandbox (`${sl.app.environmentPath}`). Replace it to describe the setup of a consumer.";
    };
    memo.enable = mkOption {
      type = types.unspecified;
      visible = false;
      description = "Removed.";
    };
    environmentText = mkOption {
      type = types.lines;
      default = "";
      description = "Appended to the environment doc of the sandbox (`${sl.app.environmentPath}`), which the agent loads every session: per-user notes, `@` imports and read-when triggers. Also a memo every session gets, in the memo store of the launcher.";
    };
  };

  options.build.environment = mkOption {
    type = types.attrsOf types.anything;
    internal = true;
    readOnly = true;
    description = "The environment doc, for an app that binds it elsewhere too or feeds an agent that follows no `@` imports: `doc` the file bound at environmentPath, `file` the part it imports (environmentFile), `generated` the part of this launcher as text, `store` the memo store of the launcher.";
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
      "--ro-bind ${./environment.memo} ${sl.memoDir}/core.memo"
      "--ro-bind ${sl.environment}/environment.memo ${sl.memoDir}/app.memo"
      "--ro-bind ${launcherStore} ${sl.memoDir}/launcher.memo"
    ];
    build.assertions = lib.optional options.memo.enable.isDefined {
      assertion = false;
      message = "${ids.opt}memo.enable is removed: every sandbox has its memo stores in ${sl.memoDir}. List ${sl.memoDir}/*.memo in memo's config, and give the launcher memo's package in path and memo's config in files";
    };
  };
}
