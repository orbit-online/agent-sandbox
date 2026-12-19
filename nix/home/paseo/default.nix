{ inputs }:
import ../sandbox { inherit inputs; } {
  name = "paseo";
  appId = "sh.paseo.Paseo";
  displayName = "Paseo";
  # Paseo runs several agents, so the broker names the sandbox that asks
  agent = "Paseo";
  description = "Paseo";
  # The path a CLAUDE.md of the user imports, as in the sandbox of Claude Desktop
  environmentPath = "/etc/claude/environment.md";
  environment = ./environment.memo;
  modules = [
    ./app.nix
    ./agents.nix
    ./plugins.nix
    ./settings.nix
  ];
}
