# Claude Code reads the mcpServers of ~/.claude.json whatever settingSources the SDK sessions of Paseo pass.
# /etc/claude-code/managed-mcp.json is exclusive and would shut out the `paseo` server of Paseo.
# Codex merges /etc/codex/config.toml below ~/.codex/config.toml table by table, the user winning a key (Codex
# rust-v0.172.0). Paseo puts developer_instructions ahead of its own for a thread.
# Paseo leaves CLAUDE_CONFIG_DIR and CODEX_HOME unset, so these are the files the agents read.
{
  lib,
  pkgs,
  config,
  sl,
  launcherName,
  ...
}:
let
  ids = sl.idsOf launcherName;
  servers = config.build.mcpServers;
  mcpServers = pkgs.writeText "paseo-mcp-servers${ids.suffix}.json" (builtins.toJSON servers);
  # Codex follows no import, so the doc goes in whole. Of a stdio server it takes command, args and env alone.
  codexConfig =
    pkgs.runCommand "paseo-codex-config${ids.suffix}.toml"
      {
        nativeBuildInputs = [
          pkgs.jq
          pkgs.remarshal
        ];
        inherit (config.build.environment) generated;
        file = config.build.environment.file;
        servers = mcpServers;
      }
      ''
        { cat "$file"; echo; printf '%s' "$generated"; } >doc.md
        jq -n --rawfile doc doc.md --slurpfile s "$servers" '{
          developer_instructions: $doc,
          mcp_servers: ($s[0] | map_values({command} + (if .args then {args} else {} end) + (if .env then {env} else {} end)))
        }' >config.json
        json2toml config.json $out
      '';
  claudeJson = sl.hostBindOf config ".claude.json";
in
{
  options.claudeCode.environmentImport = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Import the environment doc of the sandbox (`${sl.app.environmentPath}`) into the managed memory of Claude Code, `/etc/claude-code/CLAUDE.md`. Turn it off when the instructions of the user load the memo stores in `${sl.memoDir}`.";
  };

  config = {
    build.assertions = [
      {
        assertion = !servers ? paseo;
        message = "${ids.opt}mcpServers.paseo has the name of the server Paseo gives its agents itself; rename the server";
      }
    ];
    files."/etc/claude-code/CLAUDE.md" = {
      enable = config.claudeCode.environmentImport;
      text = "@${sl.app.environmentPath}\n";
    };
    files."/etc/codex/config.toml".source = codexConfig;
    build.storeRoots = [ mcpServers ];
    build.stateVars = {
      MCP_SERVERS = "${mcpServers}";
      MCP_RECORD = "${sl.homeOf config}/.local/state/agent-sandbox/mcp-servers.json";
      # A file bound from the host belongs to the host, and is out of reach of the confined step, which binds
      # directories
      CLAUDE_JSON = lib.optionalString (claudeJson == null) "${sl.homeOf config}/.claude.json";
    };
  };
}
