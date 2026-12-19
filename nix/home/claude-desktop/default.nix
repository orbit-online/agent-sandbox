{ inputs }:
import ../sandbox { inherit inputs; } {
  name = "claude-desktop";
  appId = "com.anthropic.Claude";
  displayName = "Claude";
  agent = "Claude";
  description = "Claude Desktop";
  # The path a CLAUDE.md of the user imports
  environmentPath = "/etc/claude/environment.md";
  environment = ./environment.memo;
  modules = [
    ./app.nix
    ./mcp.nix
    ./scratchpad.nix
  ];
}
