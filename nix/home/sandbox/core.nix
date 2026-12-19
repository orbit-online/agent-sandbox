{
  lib,
  pkgs,
  config,
  osConfig,
  inputs,
  sl,
  launcherName,
  ...
}:
let
  ids = sl.idsOf launcherName;
  home = sl.homeOf config;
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
    vars = config.build.stateVars;
    # A function, so shellcheck sees the variables of the app used
    prelude = "app_home() {\n:\n${config.build.stateHome}}\n";
  };
  clean = src: if src == "/" then "/" else lib.removeSuffix "/" src;
  binds = lib.filterAttrs (_: m: m.type == "bind") config.permissions.mounts;
  writable = lib.mapAttrsToList (_: b: clean b.src) (lib.filterAttrs (_: b: b.enable && b.rw) binds);
  # nixpak binds the store paths of the closure over these, so its bwrap mounts them in M1, which the FHS env passes on
  # to M2
  bwrapBinds = [
    "/nix"
    "/nix/store"
  ];
  # The /etc/hosts of the host points at its loopback and at networks the netns doesn't reach
  hosts = pkgs.writeText "${ids.sandbox}-hosts" ''
    127.0.0.1 localhost
    ::1 localhost
    127.0.0.2 ${ids.sandbox}
  '';
  identity = {
    "/etc/hostname" = "${pkgs.writeText "${ids.sandbox}-hostname" "${ids.sandbox}\n"}";
    "/etc/hosts" = "${hosts}";
    "/etc/machine-id" = "${ids.etc}/machine-id";
    "/etc/passwd" = "${ids.etc}/passwd";
    "/etc/group" = "${ids.etc}/group";
  };
  # The host file at its own path and a store path are taken as they are
  written = lib.filterAttrs (f: src: src != "/etc/${f}" && !lib.hasPrefix "${builtins.storeDir}/" src) (
    lib.genAttrs [ "machine-id" "passwd" "group" ] (f: clean config.permissions.mounts."/etc/${f}".src)
  );
  # The launch puts the value of a variable between double quotes in bash
  quoted = lib.escape [
    "\\"
    "\""
    "$"
    "`"
  ];
  devices = lib.attrNames (lib.filterAttrs (_: d: d.enable) config.permissions.devices);
  mounts = pkgs.writeText "${ids.sandbox}-mounts.json" (
    builtins.toJSON {
      mounts =
        map (
          m:
          {
            inherit (m) type rw;
            dest = clean m.path;
          }
          // lib.optionalAttrs (m.type == "bind") (
            { source = clean m.src; } // lib.optionalAttrs (m.missing != "fail") { inherit (m) missing; }
          )
        ) (sl.byDepth (lib.filterAttrs (path: _: !lib.hasAttr path bwrapMounts) config.permissions.mounts))
        ++ map (d: {
          type = "bind";
          rw = true;
          source = d;
          dest = d;
          missing = "skip";
        }) devices
        ++ map (f: {
          type = "bind";
          rw = false;
          source = "${f.source}";
          dest = f.path;
        }) (sl.byDepth config.files);
      inherit (sl) stateRoot runtimeDir;
      inherit (ids) stateDir;
    }
  );
  bwrapMounts = lib.filterAttrs (path: _: lib.elem path bwrapBinds) binds;
  bwrapArgs =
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
    ) (sl.byDepth (lib.filterAttrs (_: b: b.rw == rw) bwrapMounts));
  # The checks read a source as written, so it must be the one spelling of itself (/run/./user/1000 is the runtime dir,
  # <state dir>/home/.. the state dir).
  # In /proc and /var/run every path of the host has another name, and the /proc of the host opens the root of every
  # process of the user.
  # The state root, $XDG_RUNTIME_DIR and its .flatpak and agent-sandbox dirs hold the state of other sandboxes, the
  # sockets of the broker, and the nixpak instance info the broker and the launcher take as the identity of a sandbox.
  # internal/denied is the same rule, for the attach and the grants of the broker.
  # The attach opens a source without following a link, so it mounts the path checked here.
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
        || sl.holds src sl.stateRoot
        || (sl.holds sl.stateRoot src && !sl.holds ids.stateDir src);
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
  refusedBinds = lib.filterAttrs (_: b: b.enable && sourceRefusal b.src != null) binds;
  refusedDevices = lib.filter (d: sourceRefusal d != null) devices;
  # bwrap follows a link at a source, so a source of bwrapBinds beneath one the sandbox writes would mount what the
  # sandbox put there on the next launch (CVE-2024-42472 in Flatpak, L10). The bwrap of the state script binds the home
  # dirs the same way, and the launcher writes the identity files through a link in a folder above them.
  # Compared as written, so only for sources sourceRefusal lets through, which are clean.
  # The store directly in the source of /nix aside: the launcher checks it before every launch, and this checks the
  # source of /nix.
  holder =
    written:
    let
      src = clean written;
    in
    if sourceRefusal written != null || src == "${clean config.permissions.mounts."/nix".src}/store" then
      null
    else
      lib.findFirst (w: w != src && sl.holds w src) null writable;
  hostWritten = map clean (config.build.homeDirs ++ lib.attrValues written);
  nestedBinds = lib.mapAttrs (_: b: b // { holder = holder b.src; }) (
    lib.filterAttrs (
      path: b: b.enable && (lib.hasAttr path bwrapMounts || lib.elem (clean b.src) hostWritten) && holder b.src != null
    ) binds
  );
in
{
  config = {
    env =
      lib.genAttrs [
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
        HOME.value = quoted config.user.home;
        USER.value = quoted config.user.name;
        SHELL = "/run/current-system/sw/bin/bash";
        NIXOS_OZONE_WL = "1";
        AGENT_SANDBOX_NOTIFY.value = "\${XDG_RUNTIME_DIR}/agent-sandbox-notify.sock";
        # Chromium takes the first desktop it knows. On GNOME it hands the tray its icon as a file in the /tmp of the
        # sandbox, which the shell can't read; on COSMIC as pixmaps, with the same GTK theme and proxy settings. GLib
        # and the checks of the app still find GNOME in the list
        XDG_CURRENT_DESKTOP = "\${XDG_CURRENT_DESKTOP:+\${XDG_CURRENT_DESKTOP/GNOME/COSMIC:GNOME}}";
      };
    permissions.mounts = {
      "/sys".type = lib.mkDefault "sysfs";
      "/tmp" = {
        type = lib.mkDefault "tmpfs";
        rw = lib.mkDefault true;
      };
      ${config.user.home} = {
        src = lib.mkDefault ids.home;
        rw = true;
      };
    }
    // lib.mapAttrs (_: src: { src = lib.mkDefault src; }) identity;
    build.coreMounts = [
      "/sys"
      "/tmp"
      config.user.home
    ]
    ++ lib.attrNames identity;

    build.devices = devices;
    build.mounts = mounts;
    build.stateVars = {
      APP = sl.app.name;
      NIX_DIR = config.permissions.mounts."/nix".src;
      STORE_DIR = config.permissions.mounts."/nix/store".src;
      SANDBOX_HOME = home;
      RESOLV_CONF = "${home}/.config/resolv.conf";
      SCHEMA_DIR = pkgs.glib.getSchemaPath pkgs.gsettings-desktop-schemas;
    };
    build.homeDirs = lib.mkBefore [ home ];
    build.launcherConfig.identity = written;
    build.storeRoots = lib.optional config.features.gpu.enable graphicsDrivers;
    build.state = sl.script "confine.sh" {
      name = "${ids.sandbox}-state";
      vars = {
        BWRAP = lib.getExe' pkgs.bubblewrap "bwrap";
        CLOSURE = "${pkgs.closureInfo { rootPaths = [ stateInner ]; }}/store-paths";
        COMMAND = lib.getExe stateInner;
      };
    };
    build.assertions = [
      {
        assertion = config.user.home != "/" && sl.cleanPath config.user.home;
        message = "${ids.opt}user.home is ${config.user.home}, which isn't a clean absolute path below / (no ., .. or empty segments, no trailing slash)";
      }
    ]
    ++ lib.optionals (launcherName != null) [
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
        message = "${ids.opt}permissions.mounts.\"${path}\" binds ${b.src}, ${sourceRefusal b.src}";
      }) refusedBinds
      ++ map (d: {
        assertion = false;
        message = "${ids.opt}permissions.devices.\"${d}\", ${sourceRefusal d}";
      }) refusedDevices
      ++ lib.mapAttrsToList (path: b: {
        assertion = false;
        message = "${ids.opt}permissions.mounts.\"${path}\" binds ${b.src}, which lies beneath ${b.holder}, a directory the sandbox writes: it can put a link in its place, which the next launch would follow to anything you reach. Bind it from somewhere the sandbox can't write, or leave it to the bind that holds it";
      }) nestedBinds;

    build.sandboxed =
      inputs.nixpak.lib.nixpak
        {
          inherit lib;
          pkgs = nixpakPkgs;
        }
        {
          config =
            { ... }:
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
                bind.rw = bwrapArgs true;
                bind.ro = bwrapArgs false;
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
