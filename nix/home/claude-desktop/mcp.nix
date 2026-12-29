{
  lib,
  pkgs,
  config,
  inputs,
  sl,
  ...
}:
let
  # The Bash tool sources CLAUDE_ENV_FILE before each command. claude mcp serve runs no SessionStart hook, which drops
  # the ugrep and bfs functions of the shell snapshot that shadow grep and find
  bashEnv = pkgs.writeText "claude-bash-env" "unset -f grep find 2>/dev/null\n";
  servers = {
    filesystem = {
      command = lib.getExe (
        pkgs.writeShellApplication {
          name = "mcp-server-filesystem";
          runtimeInputs = [ pkgs.jq ];
          # Claude Desktop rejects the draft-07 $schema the server declares (modelcontextprotocol/servers#4841).
          # Without the roots of the client, the arguments stay the allowed directories
          text = ''
            jq -c --unbuffered 'select(.method != "notifications/roots/list_changed")
              | if .method == "initialize" then del(.params.capabilities.roots) end' |
              ${lib.getExe pkgs.mcp-server-filesystem} "$@" |
              jq -c --unbuffered 'walk(if type == "object" then del(."$schema") else . end)'
          '';
        }
      );
      args = lib.attrNames (lib.filterAttrs (_: b: b.enable && b.mcp) config.permissions.mounts);
    };
    claude-code = {
      command = lib.getExe (inputs.llm-agents.overlays.shared-nixpkgs pkgs pkgs).llm-agents.claude-code;
      args = [
        "mcp"
        "serve"
      ];
      env = {
        PATH = sl.searchPathOf config;
        CLAUDE_ENV_FILE = "${bashEnv}";
        NIX_CONF_DIR = "${sl.nixConf}";
      };
    };
  };
in
{
  config = {
    mcpServers = lib.mapAttrs (_: lib.mapAttrs (_: lib.mkDefault)) servers;
    build.reservedMcpServerNames = lib.attrNames servers;
    build.storeRoots = [
      (pkgs.writeText "mcp-servers.json" (builtins.toJSON config.build.mcpServers))
      bashEnv
    ];
  };
}
