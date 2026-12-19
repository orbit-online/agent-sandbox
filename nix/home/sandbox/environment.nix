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
  # The state root lies in the home of the user on the host, which a sandbox under a name and home of its own keeps out
  # of view
  shownSource =
    src:
    if sl.holds sl.stateRoot src then
      "from `${lib.removePrefix "${sl.stateRoot}/" src}` in the state root"
    else
      "from `${src}`";
  mounts =
    lib.concatMapStrings
        (
          m:
          "- `${sl.shownPath m.path}` (${
            lib.concatStringsSep ", " (
              [ (if m.rw then "rw" else "ro") ]
              ++ lib.optional (m.type != "bind") m.type
              ++ (config.build.environmentMount m).tags
              ++ lib.optional (m.type == "bind" && m.src != m.path) (shownSource m.src)
            )
          })\n"
        )
        (
          lib.sortOn (m: m.path) (
            lib.mapAttrsToList (path: m: m // { inherit path; }) (
              lib.filterAttrs (
                path: m: m.enable && (config.build.environmentMount (m // { inherit path; })).listed
              ) config.permissions.mounts
            )
          )
        )
    + lib.concatMapStrings (d: "- `${d}` (dev, if present)\n") config.build.devices;
  features = lib.concatMapStrings (
    f: "- `${f.name}`: ${f.description}${lib.optionalString (f.note != "") ". ${f.note}"}\n"
  ) config.build.features;
  journal = "The journal of this sandbox: `${config.permissions.journal}`.\n";
  path = ''
    ${lib.concatMapStrings (d: "`${d}`, then ") config.extraPath}the packages
    ${lib.concatMapStringsSep ", " lib.getName (sl.sandboxPackagesOf config)}.
  '';
  generated = ''
    ## Mounts

    ${mounts}
    ${lib.optionalString (features != "") ''
      ## Features

      On for this launcher. What each adds is among the mounts above and the rest of this file.

      ${features}
    ''}## Journal

    ${journal}
    ## PATH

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
      What the launcher of this sandbox adds to the core's and the app's stores: its mounts, features, journal and PATH.
      -- store/properties --
      version=1.0
      name=agent-sandbox/launcher
      description=The mounts, features, journal and PATH of the launcher of the sandbox you run in.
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
    + memo "launcher-mounts" "topic=agent-sandbox component=filesystem environment.container=agent-sandbox" mounts
    + lib.optionalString (features != "") (
      memo "launcher-features" "topic=agent-sandbox component=filesystem environment.container=agent-sandbox" (
        "On for this launcher; what each adds is among its mounts and in the other memos of the sandbox.\n\n" + features
      )
    )
    + memo "launcher-journal" "topic=agent-sandbox component=systemd environment.container=agent-sandbox" journal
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
