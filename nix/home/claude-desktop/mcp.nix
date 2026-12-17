# The app's own MCP servers: the sandbox's filesystem (its binds) and claude-code
{
  lib,
  pkgs,
  config,
  inputs,
  sl,
  ...
}:
let
  # The Bash tool sources CLAUDE_ENV_FILE before each command. The Code tab gets this from the SessionStart hook,
  # which claude mcp serve does not run. Drops the snapshot's ugrep/bfs shadows of grep and find
  bashEnv = pkgs.writeText "claude-bash-env" "unset -f grep find 2>/dev/null\n";
  servers = {
    filesystem = {
      command = lib.getExe (
        pkgs.writeShellApplication {
          name = "mcp-server-filesystem";
          runtimeInputs = [ pkgs.jq ];
          # Claude Desktop rejects the draft-07 $schema the server declares (modelcontextprotocol/servers#4841).
          # The client's roots are dropped, so the CLI args stay the allowed dirs
          text = ''
            jq -c --unbuffered 'select(.method != "notifications/roots/list_changed")
              | if .method == "initialize" then del(.params.capabilities.roots) end' |
              ${lib.getExe pkgs.mcp-server-filesystem} "$@" |
              jq -c --unbuffered 'walk(if type == "object" then del(."$schema") else . end)'
          '';
        }
      );
      args = lib.attrNames (lib.filterAttrs (_: b: b.enable && b.mcp) config.permissions.binds);
    };
    claude-code = {
      command = lib.getExe inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.claude-code;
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
