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
in
{
  options.storeGc.frequency = sl.frequencyOption "weekly" (
    "How often to collect the Nix store of the sandbox (a new GC root of the launcher starts a collection "
    + "whatever this says)"
  );
  config = {
    env.NIX_CONF_DIR = "${sl.nixConf}";
    permissions.mounts = {
      "/nix" = {
        src = lib.mkDefault "${ids.stateDir}/nix";
        rw = true;
      };
      # A separate mount allows /nix/store to live on another disk. A nested namespace can still rename the
      # directory (S12), so the launcher also checks its identity.
      "/nix/store" = {
        src = lib.mkDefault "${lib.removeSuffix "/" config.permissions.mounts."/nix".src}/store";
        rw = true;
      };
    };
    build.coreMounts = [
      "/nix"
      "/nix/store"
    ];
    build.storeRoots = [ sl.nixConf ];
    build.sw = [ storeGc ];
    build.nixpak = [ { bubblewrap.extraStorePaths = [ storeRoots ]; } ];
    build.userUnits =
      sl.timer "${app}-store-gc" config.storeGc.frequency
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
      };
    build.launcherConfig = {
      nixDir = config.permissions.mounts."/nix".src;
      storeDir = config.permissions.mounts."/nix/store".src;
      storeRoots = "${storeRoots}";
      storeRootsLink = "${ids.sandbox}-store-roots";
    };
  };
}
