# Claude Desktop, one app on the sandbox's core (nix/home/sandbox): its descriptor, which the core turns into
# agent-sandbox.claude-desktop, and what is Claude Desktop's alone, in app.nix and mcp.nix
{ inputs }:
import ../sandbox { inherit inputs; } {
  name = "claude-desktop";
  appId = "com.anthropic.Claude";
  displayName = "Claude";
  agent = "Claude";
  description = "Claude Desktop";
  # Where the user's CLAUDE.md imports it from
  environmentPath = "/etc/claude/environment.md";
  environment = ./environment.memo;
  modules = [
    ./app.nix
    ./mcp.nix
  ];
}
