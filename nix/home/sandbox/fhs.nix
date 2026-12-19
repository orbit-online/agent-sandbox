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
  # The entries of the /etc/hosts of the host point at its loopback or at networks the netns doesn't reach.
  # The hostname line is the one NixOS writes: the UTS namespace starts with the hostname of the host
  hosts =
    let
      inherit (osConfig.networking) hostName domain;
      # FQDN first, as in nixos/modules/config/networking.nix
      hostNames =
        lib.optional (hostName != "" && domain != null) "${hostName}.${domain}"
        ++ lib.optional (hostName != "") hostName;
    in
    pkgs.writeText "${app}-hosts" (
      ''
        127.0.0.1 localhost
        ::1 localhost
      ''
      + lib.optionalString (hostNames != [ ]) "127.0.0.2 ${toString hostNames}\n"
    );
  # /run/current-system links into the system closure: the PATH tools, bash (SHELL) and the fallback locale archive
  # of glibc come from this instead
  currentSystemSw = pkgs.buildEnv {
    name = "${app}-sw";
    paths = sl.sandboxPackagesOf config ++ config.build.sw;
  };
  # No shadow, sudoers, nix (NIX_CONF_DIR) or shell rc files: the shell of the sandbox is bash with the /etc/profile of
  # the FHS env
  etcEntries =
    sl.hostEtc
    ++ [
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
  # Bound from here: the /etc of the host links into the store paths of its generation, which a host GC empties under
  # a running sandbox. A source in /etc links within the tree, as in /etc/static (localtime to zoneinfo)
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

  # Of the stock user units, only the targets and slices the units of the module need
  userUnits =
    let
      stock = "${osConfig.systemd.package}/example/systemd/user";
      wants = suffix: lib.filter (lib.hasSuffix suffix) (lib.attrNames config.build.userUnits);
    in
    pkgs.runCommand "${app}-user-units" { } ''
      mkdir -p $out/timers.target.wants $out/paths.target.wants
      for u in default.target basic.target sockets.target timers.target paths.target shutdown.target exit.target         systemd-exit.service app.slice background.slice session.slice; do
        cp ${stock}/$u $out/
      done
      ${lib.concatStrings (
        lib.mapAttrsToList (n: text: "cp ${pkgs.writeText n text} $out/${n}
") config.build.userUnits
      )}
      # The module's timers take their OnCalendar= from options (store.nix): refuse one systemd wouldn't parse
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
    '';
  appRunScript = sl.script "app-run.sh" {
    name = "${app}-app-run";
    vars = {
      APP = app;
      SETSID = lib.getExe' pkgs.util-linux "setsid";
      SYSTEMD = "${osConfig.systemd.package}/lib/systemd/systemd";
      USER_UNITS = "${userUnits}";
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
      # The app in its FHS env (the app's modules)
      config.build.app
      sl.xdgOpen
      currentSystemSw
      etc
    ];
    build.nixpak = [
      {
        bubblewrap.bind.ro = lib.mkAfter (
          etcBinds
          ++ [
            [
              "${currentSystemSw}"
              "/run/current-system/sw"
            ]
          ]
        );
      }
    ];
    build.fhsBwrapArgs = [
      # For app-pid.sh, which drops it before anything else runs
      "--cap-add CAP_CHECKPOINT_RESTORE"
      # Written by the bwrap of the launcher, mode parent
      "--ro-bind-data 22 /etc/subuid"
      "--ro-bind-data 23 /etc/subgid"
      # The store again, as the root of a chroot store: buildFHSEnv puts a tmpfs on etc/ of its glibc (for
      # ld.so.cache), which every process in the sandbox inherits, so with the default store a closure holding that
      # glibc fails to verify, export or reach a build sandbox as it is. The outer /nix has no tmpfs. Opt-in, with
      # `--store local?root=`: run, shell and develop need a store without a root, as the helper of a chroot store
      # can't bind or overlay /nix/store over the locked mounts of the closure
      "--bind /nix ${sl.nixRoot}/nix"
    ];

    # Binds onto a store path or into /etc go into the bwrap of the FHS env: nixpak binds /nix/store after every bind.ro
    # entry, and the FHS env makes its own /etc
    build.fhsEnvArgs =
      args:
      args
      // {
        unsharePid = true;
        runScript = "${lib.getExe appPidScript} ${args.runScript or "bash"}";
        extraBwrapArgs =
          args.extraBwrapArgs or [ ]
          ++ config.build.fhsBwrapArgs
          # Shallowest first, so a file in a bound directory overrides it
          ++ map (f: "--ro-bind ${f.source} ${lib.escapeShellArg f.path}") (sl.byDepth config.files);
        profile = args.profile or "" + builtins.readFile ./fhs-profile.sh;
        extraBuildCommands = args.extraBuildCommands or "" + ''
          # Links win over the binds of the pasta module of nixpak, and a bind breaks once the host replaces the file
          ln -s ${sl.sandboxResolvConf} $out/etc/resolv.conf
          ln -s ${hosts} $out/etc/hosts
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
