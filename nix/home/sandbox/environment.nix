# What the agent in the sandbox knows about it: its environment doc at the app's environmentPath
# (/etc/claude/environment.md for Claude Desktop), and the memo stores it's rendered from in sl.memoDir: the core's, the
# app's and this launcher's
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
  # The launcher's memo store types, documents and injects the container and the app, which the core's and the app's
  # memos filter on. The other stores leave both names to it: memo takes an injected attribute, and documents a name,
  # from the stores that type it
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
      default = "${sl.environment}/environment.md";
      defaultText = lib.literalMD "`environment.md`, rendered from the memo stores";
      description = "What the agent in the sandbox knows about it, imported by the sandbox's environment doc (`${sl.app.environmentPath}`). Replace it to describe a consumer's own setup.";
    };
    memo.enable = mkOption {
      type = types.unspecified;
      visible = false;
      description = "Removed.";
    };
    environmentText = mkOption {
      type = types.lines;
      default = "";
      description = "Appended to the sandbox's environment doc (`${sl.app.environmentPath}`), which the agent loads every session: per-user notes, `@` imports and read-when triggers. Also a memo of the launcher's store that every session gets.";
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
