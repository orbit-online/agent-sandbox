{ inputs }:
import ../sandbox { inherit inputs; } {
  name = "claude-desktop";
  appId = "com.anthropic.Claude";
  displayName = "Claude";
  agent = "Claude";
  description = "Claude Desktop";
  environment = ./environment.memo;
  modules = [
    ./app.nix
    ./mcp.nix
    ./scratchpad.nix
    ../compat/environment-path.nix
  ];
}
