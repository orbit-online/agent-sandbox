# The sandbox's own single-user Nix store (lib.nix, nixConf): stateDir/nix bound at /nix, the store roots' closure
# copied in before every launch (cmd/launcher/store.go), and the maintenance the sandbox's systemd --user runs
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
  # Run by the sandbox's systemd --user (userUnits below), see environment.memo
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
  # nixpak --ro-binds every closure path, and bwrap won't mount onto the symlink a symlink store path already is in the
  # store, so those fail the build here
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
  # A timer unit, Persistent so a run missed while the sandbox wasn't running comes at its next start; none for null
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
      # One line: the value goes into the unit's text as it is
      type = lib.types.nullOr (lib.types.strMatching "[^\n]+");
      inherit default;
      example = "Mon *-*-* 04:00";
      description = ''
        ${what}, as `OnCalendar=` of its timer in the sandbox's systemd --user (systemd.time(7)), which the build
        checks with `systemd-analyze calendar`. A run missed while the sandbox wasn't running comes at its next start.
        `null` leaves the timer out.
      '';
    };
in
{
  options.storeGc.frequency = frequency "weekly" (
    "How often to collect the sandbox's Nix store (the launcher moving the GC root starts a collection "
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
      # On its own, so the sandbox can't rename it: host-side processes that join its mount namespace run binaries
      # from the closure's binds in it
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
    # The GC at storeGc.frequency and when the launcher moved the GC root (gc-pending, which the script removes), the
    # prune at scratchpadPrune.frequency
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
