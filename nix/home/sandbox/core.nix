{
  lib,
  pkgs,
  config,
  hm,
  osConfig,
  inputs,
  sl,
  launcherName,
  ...
}:
let
  ids = sl.idsOf launcherName;
  # nixpak sets the path of the D-Bus proxy at build time and builds its launcher with callPackage, so both come in
  # through the pkgs it gets
  nixpakPkgs = pkgs // {
    # nixpak binds /run into the bwrap of the proxy, where the journal namespace is
    xdg-dbus-proxy = pkgs.writeShellApplication {
      name = "xdg-dbus-proxy";
      text = ''exec ${lib.getExe' osConfig.systemd.package "systemd-cat"} --namespace=${ids.journal} --identifier=dbus-proxy -- ${lib.getExe sl.packages.dbus-proxy} "$@"'';
    };
    callPackage =
      fn: args:
      let
        drv = pkgs.callPackage fn args;
      in
      if toString fn == "${inputs.nixpak}/launcher" then
        drv.overrideAttrs (o: {
          patches = (o.patches or [ ]) ++ [ ../../patches/nixpak-launcher-reaper.patch ];
          # The patch is against the repo of nixpak, the source of the package its launcher/
          patchFlags = [ "-p2" ];
        })
      else
        drv;
  };
  # As NixOS builds /run/opengl-driver
  graphicsDrivers = pkgs.buildEnv {
    name = "graphics-drivers";
    paths = [ osConfig.hardware.graphics.package ] ++ osConfig.hardware.graphics.extraPackages;
  };
  stateInner = sl.script "state.sh" {
    name = "${ids.sandbox}-state-inner";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.glib
      osConfig.nix.package
    ]
    ++ config.build.stateInputs;
    vars = config.build.stateVars // {
      APP = sl.app.name;
      STATE_DIR = ids.stateDir;
      SANDBOX_HOME = ids.home;
      RESOLV_CONF = "${ids.home}/.config/resolv.conf";
      SCHEMA_DIR = pkgs.glib.getSchemaPath pkgs.gsettings-desktop-schemas;
    };
    # A function, so shellcheck sees the variables of the app used
    prelude = "app_home() {\n:\n${config.build.stateHome}}\n";
  };
  stateDirs = map (s: s.stateDir) sl.allSandboxes;
  ownParts = map (d: "${ids.stateDir}/${d}") [
    "home"
    "nix"
    "tmp-scratchpad"
  ];
  mounts = pkgs.writeText "${ids.sandbox}-mounts.json" (
    builtins.toJSON {
      mounts = map (f: {
        kind = "ro";
        source = "${f.source}";
        dest = f.path;
      }) (sl.byDepth config.files);
      inherit stateDirs;
      own = ownParts;
      inherit (sl) runtimeDir;
    }
  );
  # Shallowest first, so nested binds override their parents. nixpak mounts all rw binds before the ro ones
  binds =
    rw:
    map (
      b:
      if b.src == b.path then
        b.src
      else
        [
          b.src
          b.path
        ]
    ) (sl.byDepth (lib.filterAttrs (_: b: b.rw == rw) config.permissions.binds));
  devices = lib.attrNames (lib.filterAttrs (_: d: d.enable) config.permissions.devices);
  # The checks read a source as written, so it must be the one spelling of itself (/run/./user/1000 is the runtime dir,
  # <state dir>/home/.. the state dir).
  # In /proc and /var/run every path of the host has another name, and the /proc of the host opens the root of every
  # process of the user.
  # A state dir, $XDG_RUNTIME_DIR and its .flatpak and agent-sandbox dirs hold the state of other sandboxes, the
  # sockets of the broker, and the nixpak instance info the broker and the launcher take as the identity of a sandbox.
  # The attach ceiling of the broker denies the same.
  # A source that is a link on the host to one of these isn't seen here.
  sourceRefusal =
    let
      runtime =
        src:
        lib.elem src [
          "/"
          "/run"
          "/run/user"
        ]
        || builtins.match "/run/user/[^/]+(/(\\.flatpak|${sl.runtimeDir})(/.*)?)?" src != null;
      state =
        src:
        runtime src
        || lib.any (
          d:
          sl.holds src d || (sl.holds d src && !(d == ids.stateDir && lib.any (r: sl.holds r src) ownParts))
        ) stateDirs;
    in
    written:
    let
      src = if written == "/" then "/" else lib.removeSuffix "/" written;
    in
    if !sl.cleanPath src then
      "which isn't an absolute path in its clean form (no ., .. or empty segments); the checks on what no sandbox may reach read it as written"
    else if
      lib.any (alias: sl.holds alias src) [
        "/proc"
        "/var/run"
      ]
    then
      "which is /proc or /var/run or lies in one, where every path of the host has another name; no sandbox may reach those"
    else if state src then
      "which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or ${sl.runtimeDir} dir; no sandbox may reach those"
    else
      null;
  refusedBinds = lib.filterAttrs (
    _: b: b.enable && sourceRefusal b.src != null
  ) config.permissions.binds;
  refusedDevices = lib.filter (d: sourceRefusal d != null) devices;
  # bwrap follows a link at a source, so a bind or device source beneath one the sandbox writes would mount what the
  # sandbox put there on the next launch (CVE-2024-42472 in Flatpak, L10), even while it is a mount point (from a nested
  # mount namespace, Attacker 6). A read-only bind there protects nothing: moved aside, its directory is the read-write
  # one under another name.
  # Compared as written, so only for sources sourceRefusal lets through, which are clean.
  # The store beneath /nix aside: the launcher checks it before every launch.
  holder =
    let
      clean = src: if src == "/" then "/" else lib.removeSuffix "/" src;
      writable =
        lib.mapAttrsToList (_: b: clean b.src) (
          lib.filterAttrs (_: b: b.enable && b.rw) config.permissions.binds
        )
        ++ [ ids.scratchpad ];
    in
    written:
    let
      src = clean written;
    in
    if sourceRefusal written != null || src == "${ids.stateDir}/nix/store" then
      null
    else
      lib.findFirst (w: w != src && sl.holds w src) null writable;
  nestedBinds = lib.mapAttrs (_: b: b // { holder = holder b.src; }) (
    lib.filterAttrs (_: b: b.enable && holder b.src != null) config.permissions.binds
  );
  nestedDevices = lib.filter (d: holder d != null) devices;
in
{
  config = {
    env =
      lib.genAttrs [
        "HOME"
        "USER"
        "LANG"
        "LC_ALL"
        "XDG_RUNTIME_DIR"
        "WAYLAND_DISPLAY"
        "XDG_SESSION_TYPE"
        "XDG_CONFIG_DIRS"
        "XCURSOR_THEME"
        "XCURSOR_SIZE"
        # The host bus, for the D-Bus proxy of nixpak. The sandbox gets the address of the proxy
        "DBUS_SESSION_BUS_ADDRESS"
      ] (_: { })
      // {
        # nixpak binds /etc/localtime as a file, so ICU can't read the zone name from the link target
        TZ.value = osConfig.time.timeZone;
        # Not the login shell from /etc/passwd
        SHELL = "/run/current-system/sw/bin/bash";
        NIXOS_OZONE_WL = "1";
        AGENT_SANDBOX_NOTIFY.value = "\${XDG_RUNTIME_DIR}/agent-sandbox-notify.sock";
        # Chromium takes the first desktop it knows. On GNOME it hands the tray its icon as a file in the /tmp of the
        # sandbox, which the shell can't read; on COSMIC as pixmaps, with the same GTK theme and proxy settings. GLib
        # and the checks of the app still find GNOME in the list
        XDG_CURRENT_DESKTOP = "\${XDG_CURRENT_DESKTOP:+\${XDG_CURRENT_DESKTOP/GNOME/COSMIC:GNOME}}";
      };
    permissions.binds = {
      "/sys" = { };
      ${hm.home.homeDirectory} = {
        src = ids.home;
        rw = true;
      };
    }
    // lib.genAttrs (map (e: "/etc/${e}") sl.hostEtc) (_: { optional = true; });
    build.coreBinds = [
      "/sys"
      hm.home.homeDirectory
    ]
    ++ map (e: "/etc/${e}") sl.hostEtc;

    build.devices = devices;
    build.mounts = mounts;
    build.homeDirs = lib.mkBefore [ ids.home ];
    build.storeRoots = lib.optional config.features.gpu.enable graphicsDrivers;
    build.state = sl.script "confine.sh" {
      name = "${ids.sandbox}-state";
      vars = {
        BWRAP = lib.getExe' pkgs.bubblewrap "bwrap";
        CLOSURE = "${pkgs.closureInfo { rootPaths = [ stateInner ]; }}/store-paths";
        COMMAND = lib.getExe stateInner;
      };
    };
    build.assertions =
      lib.optionals (launcherName != null) [
        {
          # File names, the app ID and the Name of the .desktop file take it as is
          assertion = builtins.match "[a-z][a-z0-9-]*" launcherName != null;
          message = "agent-sandbox.${sl.app.name}: launcher name ${launcherName} must match [a-z][a-z0-9-]*";
        }
        {
          assertion = lib.stringLength launcherName <= sl.launcherNameMax;
          message = "agent-sandbox.${sl.app.name}: launcher name ${launcherName} must be at most ${toString sl.launcherNameMax} characters, so the socket paths its sandbox's name ${sl.app.name}-<name> goes into fit a socket's 107 bytes and its NUL; the longest is the broker's, /run/user/<uid>/${sl.runtimeDir}/${sl.app.name}-<name>-permissions/request.sock";
        }
      ]
      ++ lib.mapAttrsToList (path: b: {
        assertion = false;
        message = "${ids.opt}permissions.binds.\"${path}\" binds ${b.src}, ${sourceRefusal b.src}";
      }) refusedBinds
      ++ map (d: {
        assertion = false;
        message = "${ids.opt}permissions.devices.\"${d}\", ${sourceRefusal d}";
      }) refusedDevices
      ++ lib.mapAttrsToList (path: b: {
        assertion = false;
        message = "${ids.opt}permissions.binds.\"${path}\" binds ${b.src}, which lies beneath ${b.holder}, a directory the sandbox writes: it can put a link in its place, which the next launch would follow to anything you reach. Bind it from somewhere the sandbox can't write, or leave it to the bind that holds it";
      }) nestedBinds
      ++ map (d: {
        assertion = false;
        message = "${ids.opt}permissions.devices.\"${d}\", which lies beneath ${holder d}, a directory the sandbox writes: it can put a link in its place, which the next launch would follow to anything you reach. Bind it from somewhere the sandbox can't write, or leave it to the bind that holds it";
      }) nestedDevices;

    build.sandboxed =
      inputs.nixpak.lib.nixpak
        {
          inherit lib;
          pkgs = nixpakPkgs;
        }
        {
          config =
            { sloth, ... }:
            {
              imports = [ config.sandbox ] ++ config.build.nixpak;
              flatpak.appId = ids.appId;
              app.package = config.build.app;
              gpu = {
                inherit (config.features.gpu) enable;
                # Not "nixos": /run/opengl-driver links into the system closure
                provider = "bundle";
                bundlePackage = graphicsDrivers;
              };
              bubblewrap = {
                bindEntireStore = false;
                bind.rw = binds true;
                # A dev bind: nixpak mounts the /tmp tmpfs after the rw and ro binds and before the dev ones. The bwrap
                # of the FHS env binds /tmp on with nodev
                bind.dev = [
                  [
                    ids.scratchpad
                    (sloth.concat' "/tmp/claude-" sloth.uid)
                  ]
                  # After the /dev of nixpak, like the devices
                  [
                    "/run/systemd/journal.${ids.sandboxJournal}/dev-log"
                    "/dev/log"
                  ]
                ]
                ++ devices;
                # Where sd-journal and systemd-cat look. None of the sockets of the host-side journal
                bind.ro = binds false ++ [
                  [
                    "/run/systemd/journal.${ids.sandboxJournal}/socket"
                    "/run/systemd/journal/socket"
                  ]
                  [
                    "/run/systemd/journal.${ids.sandboxJournal}/stdout"
                    "/run/systemd/journal/stdout"
                  ]
                ];
                tmpfs = [ "/tmp" ];
                sockets = {
                  wayland = true;
                  # Not `permissions` options, so the audio feature has no body for them
                  pipewire = config.features.audio.enable;
                  pulse = config.features.audio.enable;
                };
                newSession = true;
                dieWithParent = true;
              };
            };
        };
  };
}
