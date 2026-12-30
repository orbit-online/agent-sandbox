# Claude Code reads ~/.claude.json regardless of the SDK's settingSources. managed-mcp.json would exclude Paseo's
# own MCP server.
# Codex rust-v0.172.0 merges system and user tables by key. OpenCode 2.5.1 gives the system file precedence even
# over Paseo's OPENCODE_CONFIG_CONTENT.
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
  instructions = lib.optional (config.instructions != "") (
    pkgs.writeText "paseo-instructions${ids.suffix}.md" config.instructions
  );
  servers = config.build.mcpServers;
  mcpServers = pkgs.writeText "paseo-mcp-servers${ids.suffix}.json" (builtins.toJSON servers);
  ownCodexKeys = lib.filter (k: config.codex.settings ? ${k}) [
    "developer_instructions"
    "mcp_servers"
  ];
  # Codex needs the instructions inline and accepts only command, args and env for stdio servers.
  codexConfig =
    pkgs.runCommand "paseo-codex-config${ids.suffix}.toml"
      {
        nativeBuildInputs = [
          pkgs.jq
          pkgs.remarshal
        ];
        instructions = lib.optional config.environmentDoc config.build.environment.body ++ instructions;
        servers = mcpServers;
        settings = pkgs.writeText "paseo-codex-settings${ids.suffix}.json" (
          builtins.toJSON config.codex.settings
        );
      }
      ''
        jq -n --slurpfile s "$servers" --slurpfile settings "$settings" '{
          mcp_servers: ($s[0] | map_values({command} + (if .args then {args} else {} end) + (if .env then {env} else {} end)))
        } + $settings[0]' >config.json
        if [[ -n $instructions ]]; then
          for f in $instructions; do
            [[ ! -s instructions.md ]] || echo >>instructions.md
            cat "$f" >>instructions.md
          done
          jq --rawfile i instructions.md '{developer_instructions: $i} + .' config.json >c.json
          mv c.json config.json
        fi
        json2toml config.json $out
      '';
  opencodeConfig = lib.filterAttrs (_: v: v != { } && v != [ ]) {
    mcp = lib.optionalAttrs (servers != { }) {
      servers = lib.mapAttrs (
        _: s:
        {
          type = "local";
          command = [ s.command ] ++ lib.optionals (s.args or null != null) s.args;
        }
        // lib.optionalAttrs (s.env or null != null) { environment = s.env; }
      ) servers;
    };
    instructions = map toString (
      lib.optional config.environmentDoc config.build.environment.body ++ instructions
    );
  };
  claudeJson = sl.hostBindOf config ".claude.json";
  claudeMd = lib.concatStringsSep "\n" (
    lib.optional config.environmentDoc "@${sl.environmentPath}\n"
    ++ lib.optional (config.instructions != "") config.instructions
  );
in
{
  options = {
    environmentDoc = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Give the agents the environment doc of the sandbox (`${sl.environmentPath}`): Claude Code an import of it in its managed memory, `/etc/claude-code/CLAUDE.md`, Codex its text as the `developer_instructions` of its system config, `/etc/codex/config.toml`, and OpenCode its text as a file of the `instructions` of its system config, `/etc/opencode/opencode.json`. On, it is the fallback for a setup without agent-memos; off, the agents learn the sandbox from the memo stores in `${sl.memoDir}`.";
    };
    codex.settings = lib.mkOption {
      inherit (pkgs.formats.toml { }) type;
      default = { };
      example = lib.literalExpression "{ analytics.enabled = false; }";
      description = "Keys of the system config of Codex, `/etc/codex/config.toml`, beside those the module writes there. `developer_instructions` and `mcp_servers` are the module's: set `instructions` and `mcpServers` instead.";
    };
  };

  config = {
    build.assertions = [
      {
        assertion = !servers ? paseo;
        message = "${ids.opt}mcpServers.paseo has the name of the server Paseo gives its agents itself; rename the server";
      }
      {
        assertion = ownCodexKeys == [ ];
        message = "${ids.opt}codex.settings sets ${lib.concatStringsSep " and " ownCodexKeys}, which the module writes from instructions and mcpServers; set those instead";
      }
    ];
    files."/etc/claude-code/CLAUDE.md" = {
      enable = claudeMd != "";
      text = claudeMd;
    };
    files."/etc/codex/config.toml".source = codexConfig;
    files."/etc/opencode/opencode.json" = lib.mkIf (opencodeConfig != { }) {
      source = (pkgs.formats.json { }).generate "paseo-opencode${ids.suffix}.json" opencodeConfig;
    };
    build.storeRoots = [ mcpServers ];
    build.stateVars = {
      MCP_SERVERS = "${mcpServers}";
      MCP_RECORD = "${sl.homeOf config}/.local/state/agent-sandbox/mcp-servers.json";
      # The confined setup step can update files in bound directories only. A host file mounted directly stays
      # under host control.
      CLAUDE_JSON = lib.optionalString (claudeJson == null) "${sl.homeOf config}/.claude.json";
    };
  };
}
