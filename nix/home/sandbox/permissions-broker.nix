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
  ids = sl.idsOf launcherName;
  commandsOf =
    withRun:
    lib.mapAttrsToList (
      name: c:
      {
        inherit name;
        inherit (c) description bounding exclusive;
        commands = lib.mapAttrs (
          _: cmd:
          {
            inherit (cmd)
              description
              arguments
              result
              timeout
              ;
          }
          // lib.optionalAttrs (cmd.maxValidity != null) { inherit (cmd) maxValidity; }
          // lib.optionalAttrs withRun { inherit (cmd) run consent; }
        ) c.commands;
      }
      # The consent, written for the user, stays with the broker
      // lib.optionalAttrs withRun { inherit (c) consent; }
    ) config.permissions.commands;
  permissionsDir = ids.permissions;
  runtime = "\${XDG_RUNTIME_DIR}/${sl.runtimeDir}";
  permissionsUnit = "${ids.sandbox}-permissions";
  permissionsTitle = "${sl.app.displayName} permissions${
    lib.optionalString (launcherName != null) " (${launcherName})"
  }";
  permissionsConfig = pkgs.writeText "permissions${ids.suffix}.json" (builtins.toJSON brokerConfig);
  brokerConfig = {
    inherit (sl.app) agent;
    inherit (config.permissions.broker) totp;
    inherit (ids) appId sandbox;
    grantDir = "${runtime}/${permissionsDir}";
    controlSocket = "${runtime}/${permissionsDir}-control.sock";
    unit = "${permissionsUnit}.service";
    inherit (ids) slice;
    sandboxGrantDir = "/run/permissions";
    window = [
      (lib.getExe sl.packages.permissions-window)
      "--app-id=${ids.appId}"
      "${runtime}/${permissionsDir}-control.sock"
      permissionsTitle
    ];
    inherit (sl) stateRoot runtimeDir;
    inherit (ids) stateDir;
    folders = lib.mapAttrsToList (path: f: {
      inherit path;
      inherit (f) rw;
    }) (lib.filterAttrs (_: f: f.enable) config.permissions.folders);
    # null: no port capability
    netnsNetkit =
      if config.permissions.network.enable then "${osConfig.security.wrapperDir}/netns-netkit" else null;
    commands = commandsOf true;
    sockets = lib.mapAttrsToList (
      name: sock:
      {
        inherit name;
        inherit (sock) description bounding;
      }
      // lib.optionalAttrs (sock.path != null) { inherit (sock) path; }
      // lib.optionalAttrs (sock.grantedBy != null) { inherit (sock) grantedBy; }
    ) config.permissions.sockets;
    grants = map (g: { inherit (g) capability params; }) (
      lib.filter (g: g.enable) (lib.attrValues config.permissions.grants)
    );
    overview =
      let
        nixpak = config.build.sandboxed.config;
        sockets = {
          wayland = "Wayland";
          pipewire = "PipeWire";
          pulse = "PulseAudio";
          x11 = "X11";
        };
        socketsOn = lib.attrNames (lib.filterAttrs (_: on: on == true) nixpak.bubblewrap.sockets);
      in
      {
        mounts = lib.sortOn (m: m.path) (
          lib.mapAttrsToList (
            path: m:
            {
              path = sl.shownPath path;
              inherit (m) type rw;
              optional = m.type == "bind" && m.missing == "skip";
            }
            // lib.optionalAttrs (m.type == "bind") { inherit (m) src; }
          ) (lib.filterAttrs (_: m: m.enable) config.permissions.mounts)
        );
        inherit (config.build) devices;
        # Feature permissions are already included in the resolved settings.
        inherit (config.build) features;
        dbus = config.build.dbusRules;
        network =
          if config.permissions.network.enable && !config.permissions.network.uplink.enable then
            "Its own network namespace, joined to the host by a netkit pair for granted ports alone"
          else if config.permissions.network.enable then
            "Its own network namespace, joined to the host by a netkit pair whose programs let it out only through the uplinks, NATed: no host-only services, routes or abstract sockets"
          else
            "Its own network namespace with lo alone: no network";
        implicit =
          lib.optional (socketsOn != [ ])
            "Sockets: ${lib.concatMapStringsSep ", " (s: sockets.${s} or s) socketsOn}"
          ++ lib.optional nixpak.gpu.enable "GPU: /dev/dri, with the host's graphics drivers (${nixpak.gpu.provider})"
          ++ [
            "From the Nix store, read-only: the app's closure, /etc's ${
              lib.concatStringsSep ", " config.build.etcEntries
            }${
              lib.concatMapStrings (f: ", ${f}") (lib.attrNames (lib.filterAttrs (_: f: f.enable) config.files))
            }"
            "/run/permissions: this broker's grant directory, read-only"
          ];
      };
  };
in
{
  options.build.permissionsConfig = lib.mkOption {
    type = lib.types.raw;
    internal = true;
    visible = false;
    readOnly = true;
    default = brokerConfig;
  };
  config = {
    mcpServers.permissions = lib.mkIf config.permissions.broker.enable (
      lib.mapAttrs (_: lib.mkDefault) {
        command = lib.getExe sl.packages.permissions-broker;
        args = [
          "mcp"
        ]
        ++ lib.optional config.permissions.broker.totp "--totp"
        ++ lib.optionals (config.permissions.commands != { }) [
          "--commands"
          "${pkgs.writeText "permissions-commands.json" (builtins.toJSON (commandsOf false))}"
        ];
      }
    );
    build.reservedMcpServerNames = lib.optional config.permissions.broker.enable "permissions";
    build.nixpak = lib.optional config.permissions.broker.enable (
      { sloth, ... }:
      {
        bubblewrap.bind.ro = [
          [
            (sloth.concat' (sloth.env "XDG_RUNTIME_DIR") "/${sl.runtimeDir}/${permissionsDir}")
            "/run/permissions"
          ]
        ];
      }
    );
    build.launcherConfig.permissions =
      if config.permissions.broker.enable then
        {
          config = "${permissionsConfig}";
          dir = permissionsDir;
          unit = permissionsUnit;
          broker = lib.getExe sl.packages.permissions-broker;
          window = [
            (lib.getExe sl.packages.permissions-window)
            "--app-id=${ids.appId}"
            "${runtime}/${permissionsDir}-control.sock"
            permissionsTitle
          ];
        }
      else
        null;

    build.desktopActions = lib.mkIf config.permissions.broker.enable { Permissions = "--permissions"; };
  };
}
