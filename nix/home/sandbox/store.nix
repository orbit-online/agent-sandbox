{
  lib,
  pkgs,
  osConfig,
  config,
  sl,
  launcherName,
  ...
}:
let
  ids = sl.idsOf launcherName;
  app = sl.app.name;
  storeGc = sl.script "store-gc.sh" {
    name = "${app}-store-gc";
    vars.APP = app;
    runtimeInputs = [
      osConfig.nix.package
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.util-linux
    ];
  };
  scratchpadPrune = sl.script "scratchpad-prune.sh" {
    name = "${app}-scratchpad-prune";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
    ];
  };
  # bwrap can't bind a store path that is a symlink over its copy in the store of the sandbox
  storeRoots =
    let
      roots = config.build.storeRoots;
    in
    pkgs.runCommand "${app}-store-roots" { closure = pkgs.closureInfo { rootPaths = roots; }; }
      ''
        while read -r p; do
          [[ ! -L $p ]] || { echo "$p is a symlink, nixpak can't bind it over the sandbox store's copy" >&2; exit 1; }
        done <"$closure/store-paths"
        printf '%s\n' ${lib.escapeShellArgs roots} >$out
      '';
  timer =
    name: frequency:
    lib.optionalAttrs (frequency != null) {
      "${name}.timer" = ''
        [Timer]
        OnCalendar=${frequency}
        Persistent=true
      '';
    };
  frequency =
    default: what:
    lib.mkOption {
      # Written into the unit as it is
      type = lib.types.nullOr (lib.types.strMatching "[^\n]+");
      inherit default;
      example = "Mon *-*-* 04:00";
      description = ''
        ${what}, as `OnCalendar=` of its timer in systemd --user of the sandbox (systemd.time(7)), which the build
        checks with `systemd-analyze calendar`. A run missed while the sandbox wasn't running comes at its next start.
        `null` leaves the timer out.
      '';
    };
in
{
  options.storeGc.frequency = frequency "weekly" (
    "How often to collect the Nix store of the sandbox (a new GC root of the launcher starts a collection "
    + "whatever this says)"
  );
  options.scratchpadPrune.frequency = frequency "daily" "How often to prune Claude Code's session scratchpads";
  config = {
    env.NIX_CONF_DIR = "${sl.nixConf}";
    permissions.binds = {
      "/nix" = {
        src = "${ids.stateDir}/nix";
        rw = true;
      };
      # A mount of its own, which the sandbox can't rename: processes of the host that join its mount namespace run
      # binaries from it
      "/nix/store" = {
        src = "${ids.stateDir}/nix/store";
        rw = true;
      };
    };
    build.coreBinds = [
      "/nix"
      "/nix/store"
    ];
    build.storeRoots = [ sl.nixConf ];
    build.sw = [
      storeGc
      scratchpadPrune
    ];
    build.nixpak = [ { bubblewrap.extraStorePaths = [ storeRoots ]; } ];
    build.userUnits =
      timer "${app}-store-gc" config.storeGc.frequency
      // timer "${app}-scratchpad-prune" config.scratchpadPrune.frequency
      // {
        "${app}-store-gc.service" = ''
          [Unit]
          Description=Collect the sandbox's Nix store
          [Service]
          Type=oneshot
          ExecStart=${lib.getExe storeGc}
        '';
        "${app}-store-gc.path" = ''
          [Path]
          PathExists=/nix/var/${app}/gc-pending
        '';
        "${app}-scratchpad-prune.service" = ''
          [Unit]
          Description=Prune Claude Code's session scratchpads
          [Service]
          Type=oneshot
          ExecStart=${lib.getExe scratchpadPrune}
        '';
      };
    build.launcherConfig = {
      storeRoots = "${storeRoots}";
      storeRootsLink = "${ids.sandbox}-store-roots";
    };
  };
}
