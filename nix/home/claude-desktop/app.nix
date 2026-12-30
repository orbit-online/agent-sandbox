{
  lib,
  pkgs,
  config,
  inputs,
  sl,
  launcherName,
  ...
}:
let
  inherit (lib) mkOption types;
  ids = sl.idsOf launcherName;
  claudeCode = sl.script "claude.sh" {
    runtimeInputs = [ pkgs.coreutils ];
    dir = ./.;
  };
  asar = "${config.package.unwrapped}/lib/claude-desktop/resources/app.asar";
  patchedAsar = pkgs.runCommand "claude-desktop-app.asar" {
    nativeBuildInputs = [
      pkgs.asar
      pkgs.jq
    ];
    ASAR = asar;
    DESKTOP_NAME = ids.desktopFile;
    READY = sl.readyLine;
    RELAUNCH = toString sl.relaunchStatus;
    NOTIFY_JS = ./notify.js;
  } "source ${./patch-asar.sh}";
in
{
  options.package =
    lib.mkPackageOption (inputs.llm-agents.overlays.shared-nixpkgs pkgs pkgs).llm-agents "claude-desktop"
      { pkgsText = "(inputs.llm-agents.overlays.shared-nixpkgs pkgs pkgs).llm-agents"; };
  options.permissions.mounts = mkOption {
    type = types.attrsOf (
      types.submodule {
        options.mcp = mkOption {
          type = types.bool;
          default = true;
          description = "Expose the path to the filesystem MCP server, and list it in the environment doc when read-only.";
        };
      }
    );
  };

  config = lib.mkMerge [
    (sl.keepInHome config launcherName [
      ".claude"
      ".config/Claude"
    ] { })
    {
      permissions.mounts =
        lib.genAttrs config.build.coreMounts (_: {
          mcp = lib.mkDefault false;
        })
        // lib.optionalAttrs (launcherName == null) { "${config.user.home}/.config/Claude".mcp = lib.mkDefault false; };
      build.environmentMount = b: {
        listed = b.rw || b.mcp;
        tags = lib.optional b.mcp "MCP";
      };
      build.stateInputs = [ pkgs.jq ];
      build.stateVars = {
        DOT_CLAUDE = sl.hostPathOf config ".claude";
        CONFIG = "${sl.hostPathOf config ".config/Claude"}/claude_desktop_config.json";
        MCP_SERVERS = "${pkgs.writeText "mcp-servers.json" (builtins.toJSON config.build.mcpServers)}";
        TRAY = lib.boolToString config.features.tray.enable;
      };
      # The app writes the file too, so a merge in place of a link to the store
      build.stateHome = ''
        : "''${DOT_CLAUDE:?}" "''${CONFIG:?}" "''${MCP_SERVERS:?}" "''${TRAY:?}"
        mkdir -p "$DOT_CLAUDE" "''${CONFIG%/*}"
        # shellcheck disable=SC2016 # jq's variables
        merge "$CONFIG" '{}' jq --slurpfile m "$MCP_SERVERS" --argjson tray "$TRAY" \
          '.mcpServers = $m[0] | .preferences.menuBarEnabled = $tray' || :
      '';
      build.pathPackages = [ claudeCode ];
      # The sandbox reaches no keyring
      build.appArgs = [ "--password-store=basic" ];
      build.wrapperPrelude = ''
        args=()
        for a; do
          case $a in
            agent://new\?* | agent://new/\?*) a="claude://code/new?''${a#*\?}" ;;
          esac
          args+=("$a")
        done
        set -- "''${args[@]}"
      '';
      files.${builtins.unsafeDiscardStringContext asar}.source = patchedAsar;
      build.app = sl.fhsAppOf config config.package;
      # As the upstream com.anthropic.Claude.desktop has them
      build.desktop = {
        entries = {
          Categories = "Utility;Development";
          Comment = "Desktop application for Claude.ai";
          GenericName = "AI Assistant";
          Icon = "claude-desktop";
          Keywords = "AI;Chat;Assistant;Claude;Code;LLM";
          SingleMainWindow = "true";
          StartupNotify = "true";
          Version = "1.5";
        };
        mimeTypes = [
          "x-scheme-handler/claude"
          "x-scheme-handler/agent"
        ];
        actions = {
          NewChat = {
            name = "New chat";
            args = "claude://claude.ai/new";
          };
          NewCode = {
            name = "New Claude Code session";
            args = "claude://code/new";
          };
        };
        icons = "${config.package.unwrapped}/share/icons";
      };
      # package would add an FHS env without the module changes; the closure holds the unwrapped app anyway
      splash.agentLogo = lib.mkDefault "${config.package.unwrapped}/share/icons/hicolor/256x256/apps/claude-desktop.png";
    }
    # Claude Code reads its managed memory, in the Code tab and as the claude-code server. No entry while unset: one
    # with enable off would unmount a file the consumer writes there
    (lib.mkIf (config.instructions != "") {
      files."/etc/claude-code/CLAUDE.md".text = config.instructions;
    })
  ];
}
