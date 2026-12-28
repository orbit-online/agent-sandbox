{ inputs }:
import ../sandbox { inherit inputs; } {
  name = "paseo";
  appId = "sh.paseo.Paseo";
  displayName = "Paseo";
  # Paseo runs several agents, so the broker names the sandbox that asks
  agent = "Paseo";
  description = "Paseo";
  environment = ./environment.memo;
  modules = [
    ./app.nix
    ./agents.nix
    ./plugins.nix
    ./settings.nix
    ../compat/environment-path.nix
  ];
}
