{
  lib,
  pkgs,
  config,
  hm,
  sl,
  launcherName,
  ...
}:
let
  ids = sl.idsOf launcherName;
  reserved = config.build.reservedMcpServerNames;
  # A reserved name in programs.mcp.servers fails an assertion
  hmServers = removeAttrs (lib.optionalAttrs hm.programs.mcp.enable hm.programs.mcp.servers) reserved;
  servers = lib.mapAttrs (
    name: server:
    lib.hm.mcp.transformMcpServer {
      inherit server;
      extraTransforms = [ (lib.hm.mcp.wrapEnvFilesCommand { inherit pkgs name; }) ];
    }
  ) config.mcpServers;
in
{
  options.mcpServers = lib.mkOption {
    type = lib.types.attrsOf sl.mcpServerType;
    example = lib.literalExpression ''
      {
        github.enabled = false;
        notes.args = [ "--read-only" ];
      }
    '';
    description = ''
      The MCP servers the app gives its agents, by name, each as an entry of
      {option}`programs.mcp.servers`. Filled from {option}`programs.mcp.servers` while
      {option}`programs.mcp.enable` is on, and from the own servers of the sandbox (`permissions` of the permissions
      broker; `filesystem` and `claude-code` of Claude Desktop), each field at `mkDefault`: a definition here
      replaces that field for this launcher, and `enabled = false` leaves the server out. The app gets them as the
      clients of Home Manager do, the switched-off ones left out and `env` files read by a wrapper (Claude Desktop:
      `mcpServers` of `claude_desktop_config.json`, replaced at each launch; Paseo: `~/.claude.json` beside the
      user's own, which win a name, `/etc/codex/config.toml` and `/etc/opencode/opencode.json`). They run inside the
      sandbox, so each needs a `command`.
    '';
  };

  config = {
    mcpServers = lib.mapAttrs (_: lib.mapAttrs (_: lib.mkDefault)) hmServers;
    build.mcpServers = lib.mapAttrs (_: s: removeAttrs s [ "enabled" ]) (
      lib.filterAttrs (_: s: s.enabled or true) servers
    );
    build.assertions = lib.mapAttrsToList (
      name: s:
      let
        remote = s.url != null || s ? serverUrl;
      in
      {
        # Other clients may use remote servers in programs.mcp.servers. Reject them only when enabled here.
        assertion = s.command != null || remote && lib.hm.mcp.resolveEnabled s == false;
        message =
          if remote then
            "${ids.opt}mcpServers.${name} is a remote server (url), and the app starts local ones alone, from their command; switch it off with mcpServers.${name}.enabled = false"
          else
            "${ids.opt}mcpServers.${name} has no command, so the app can't start it${
              lib.optionalString (
                !(hmServers ? ${name} || lib.elem name reserved)
              ) "; neither programs.mcp.servers nor the sandbox has a server of that name"
            }";
      }
    ) config.mcpServers;
  };
}
