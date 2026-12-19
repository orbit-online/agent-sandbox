{
  lib,
  pkgs,
  config,
  sl,
  ...
}:
let
  app = sl.app.name;
  prune = sl.script "scratchpad-prune.sh" {
    name = "${app}-scratchpad-prune";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
    ];
    dir = ./.;
  };
in
{
  options.scratchpadPrune.frequency = sl.frequencyOption "daily" "How often to prune Claude Code's session scratchpads";
  config = {
    # Kept so the session scratchpads survive restarts
    permissions.binds."/tmp/claude-{uid}" = {
      src = "${config.stateDir}/tmp-scratchpad";
      rw = true;
      missing = "create";
      mcp = false;
    };
    build.sw = [ prune ];
    build.userUnits = sl.timer "${app}-scratchpad-prune" config.scratchpadPrune.frequency // {
      "${app}-scratchpad-prune.service" = ''
        [Unit]
        Description=Prune Claude Code's session scratchpads
        [Service]
        Type=oneshot
        ExecStart=${lib.getExe prune}
      '';
    };
  };
}
