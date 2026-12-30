{
  lib,
  pkgs,
  config,
  osConfig,
  sl,
  launcherName,
  ...
}:
let
  inherit (lib) escapeShellArg;
  ids = sl.idsOf launcherName;
  app = sl.app.name;
  # Keep PATH, SHELL and glibc's fallback locale archive independent of /run/current-system, which points into the
  # host system closure.
  currentSystemSw = pkgs.buildEnv {
    name = "${app}-sw";
    paths = sl.sandboxPackagesOf config ++ config.build.sw;
  };
  # No shadow, sudoers, nix (NIX_CONF_DIR) or shell rc files: the shell of the sandbox is bash with the /etc/profile of
  # the FHS env
  etcEntries = [
    "nsswitch.conf"
    "localtime"
    "zoneinfo"
    "os-release"
    "fonts"
    "ssl/certs"
    "pki"
  ]
  ++ lib.optional config.features.audio.enable "alsa"
  # The EGL of NVIDIA looks for its external platforms in /etc/egl/egl_external_platform.d alone, which the nvidia
  # module of nixpkgs links to /run/opengl-driver/share/egl/egl_external_platform.d/. Bound as the directory, that
  # link resolves to the drivers the gpu feature bundles, never into the system closure of the host
  ++ lib.optional config.features.gpu.enable "egl";
  # Host GC can remove the generation behind /etc while the sandbox runs. Keep relative links such as localtime to
  # zoneinfo within this tree.
  under = d: target: target == d || lib.hasPrefix "${d}/" target;
  etcFiles = lib.filterAttrs (
    _: e: e.enable && lib.any (d: under d e.target) etcEntries
  ) osConfig.environment.etc;
  etc = pkgs.runCommand "${app}-etc" { } (
    lib.concatLines (
      lib.mapAttrsToList (
        _: e:
        let
          src = toString e.source;
          up = lib.concatStrings (lib.replicate (lib.length (lib.splitString "/" e.target) - 1) "../");
        in
        ''
          mkdir -p "$(dirname "$out"/${escapeShellArg e.target})"
          ln -s ${
            escapeShellArg (if lib.hasPrefix "/etc/" src then up + lib.removePrefix "/etc/" src else src)
          } "$out"/${escapeShellArg e.target}
        ''
      ) etcFiles
    )
  );
  etcBinds = map (d: [
    "${etc}/${d}"
    "/etc/${d}"
  ]) (lib.filter (d: lib.any (e: under d e.target) (lib.attrValues etcFiles)) etcEntries);

  userUnits =
    let
      stock = "${osConfig.systemd.package}/example/systemd/user";
      wants = suffix: lib.filter (lib.hasSuffix suffix) (lib.attrNames config.build.userUnits);
    in
    pkgs.runCommand "${app}-user-units" { } ''
      mkdir -p $out/timers.target.wants $out/paths.target.wants $out/sockets.target.wants
      for u in default.target basic.target sockets.target timers.target paths.target shutdown.target exit.target         systemd-exit.service app.slice background.slice session.slice; do
        cp ${stock}/$u $out/
      done
      ${lib.concatStrings (
        lib.mapAttrsToList (n: text: "cp ${pkgs.writeText n text} $out/${n}
") config.build.userUnits
      )}
      # Validate user-supplied OnCalendar expressions with systemd's parser.
      for t in $out/${app}-*.timer; do
        [[ -e $t ]] || continue
        while read -r spec; do
          ${osConfig.systemd.package}/bin/systemd-analyze calendar "$spec" >/dev/null ||
            { echo "''${t##*/}: OnCalendar=$spec isn't a calendar spec systemd parses" >&2; exit 1; }
        done < <(sed -n 's/^OnCalendar=//p' "$t")
      done
      ${lib.concatMapStrings (n: "ln -s ../${n} $out/timers.target.wants/
") (wants ".timer")}
      ${lib.concatMapStrings (n: "ln -s ../${n} $out/paths.target.wants/
") (wants ".path")}
      ${lib.concatMapStrings (n: "ln -s ../${n} $out/sockets.target.wants/
") (wants ".socket")}
    '';
  appRunScript = sl.script "app-run.sh" {
    name = "${app}-app-run";
    vars = {
      APP = app;
      IDENT = ids.sandbox;
      SYSTEMD = "${osConfig.systemd.package}/lib/systemd/systemd";
      USER_UNITS = "${userUnits}";
      SYSTEMD_RUN = lib.getExe' osConfig.systemd.package "systemd-run";
      SYSTEMD_CAT = lib.getExe' osConfig.systemd.package "systemd-cat";
      JOURNALCTL = lib.getExe' osConfig.systemd.package "journalctl";
      ENV = lib.getExe' pkgs.coreutils "env";
      SETSID = lib.getExe' pkgs.util-linux "setsid";
      SLEEP = lib.getExe' pkgs.coreutils "sleep";
      TIMEOUT = lib.getExe' pkgs.coreutils "timeout";
    };
  };
  appPidScript = sl.script "app-pid.sh" {
    name = "${app}-app-pid";
    vars = {
      APP_PID = toString ids.appPid;
      SETPRIV = lib.getExe' pkgs.util-linux "setpriv";
      RUN = lib.getExe appRunScript;
    };
  };
in
{
  config = {
    build.etcEntries = etcEntries;
    build.userUnitsDir = userUnits;
    env.PATH = "${sl.xdgOpen}/bin:${sl.searchPathOf config}";
    build.sw = [
      pkgs.bashInteractive
      osConfig.i18n.glibcLocales
    ];
    build.storeRoots = [
      config.build.app
      sl.xdgOpen
      etc
    ];
    files."/run/current-system/sw".source = currentSystemSw;
    build.nixpak = [ { bubblewrap.bind.ro = lib.mkAfter etcBinds; } ];
    build.fhsEnvArgs =
      args:
      args
      // {
        unsharePid = true;
        # M1, where the bwrap of the FHS env starts, has no home: --chdir changes into it after the hold, once attached
        chdirToPwd = false;
        runScript = "${lib.getExe appPidScript} ${args.runScript or "bash"}";
        extraBwrapArgs =
          args.extraBwrapArgs or [ ]
          ++ [
            "--chdir ${config.user.home}"
            # For app-pid.sh, which drops it before anything else runs
            "--cap-add CAP_CHECKPOINT_RESTORE"
            # Written by the bwrap of the launcher, mode parent
            "--ro-bind-data 22 /etc/subuid"
            "--ro-bind-data 23 /etc/subgid"
            # buildFHSEnv mounts a tmpfs over glibc's etc/ for ld.so.cache. That changes the files seen by
            # verification, exports and sandboxed builds. Use `--store local?root=` to access the unmodified outer
            # /nix.
            # Keep this opt-in. For run, shell and develop the chroot helper would need to mount over locked paths
            # in /nix/store.
            "--bind /nix ${sl.nixRoot}/nix"
          ]
          ++ lib.mapAttrsToList (
            path: target: "--symlink ${escapeShellArg target} ${escapeShellArg path}"
          ) config.build.fhsSymlinks;
        profile = args.profile or "" + builtins.readFile ./fhs-profile.sh;
        extraBuildCommands = args.extraBuildCommands or "" + ''
          ln -s ${config.user.home}/.config/resolv.conf $out/etc/resolv.conf
          # The shims of subid-broker, for tools that run them by path: setuid can't work under no_new_privs
          for f in {bin,sbin}/new{u,g}idmap; do
            ln -sf ${sl.packages.subid-broker}/bin/''${f#*/} $out/usr/$f
          done
          # Electron runs xdg-open by name, without the PATH of the app
          ln -sf ${sl.xdgOpen}/bin/xdg-open $out/usr/bin/xdg-open
        '';
      };
  };
}
