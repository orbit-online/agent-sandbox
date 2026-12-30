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
  net = config.permissions.network;
  osHooks = osConfig.agent-sandbox.hooks or {
    start = [ ];
    stop = [ ];
  };
  # A nameserver line of resolv.conf takes an address alone: no prefix length or zone
  octet = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])";
  isIP =
    s:
    builtins.match "${octet}(\\.${octet}){3}" s != null
    || (
      !lib.hasInfix "/" s
      && (builtins.tryEval (builtins.deepSeq (lib.network.ipv6.fromString s) true)).success
    );
  bwrapHost = sl.bwrapOf (
    [
      "--mode=subid"
      "--newuidmap=${osConfig.security.wrapperDir}/newuidmap"
      "--newgidmap=${osConfig.security.wrapperDir}/newgidmap"
      "--subid-broker=${lib.getExe sl.packages.subid-broker}"
      "--mounts=${config.build.mounts}"
      "--units=${
        builtins.toJSON {
          systemdRun = lib.getExe' osConfig.systemd.package "systemd-run";
          systemctl = lib.getExe' osConfig.systemd.package "systemctl";
          app = ids.appUnit;
          prefix = ids.unitPrefix;
          inherit (ids) slice journal;
          inherit (config.build) sandboxJournal;
          systemdCat = lib.getExe' osConfig.systemd.package "systemd-cat";
        }
      }"
    ]
    ++ lib.optional (osHooks.start != [ ]) "--hooks=${
      builtins.toJSON (
        {
          exe = "${osConfig.security.wrapperDir}/sandbox-hooks";
          name = ids.sandbox;
        }
      )
    }"
    ++ lib.optional net.enable "--net=${
      builtins.toJSON {
        netnsNetkit = "${osConfig.security.wrapperDir}/netns-netkit";
        nsenter = lib.getExe' pkgs.util-linux "nsenter";
        ip = lib.getExe' pkgs.iproute2 "ip";
        inherit (net) mdns;
        hostOnly = !net.uplink.enable;
        name = ids.sandbox;
      }
    }"
    ++ lib.optional (net.hooks != { }) "--net-hooks=${
      builtins.toJSON {
        nsenter = lib.getExe' pkgs.util-linux "nsenter";
        hooks = lib.attrValues net.hooks;
      }
    }"
  );
  nixpak = config.build.sandboxed.config;
in
{
  options.permissions.network.enable = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = ''
      Connect the sandbox via netkit and allow the broker to grant ports.
      Disable this to start with loopback alone. Network hooks can still configure other devices.
      To keep port grants without LAN or Internet access, disable only `permissions.network.uplink.enable`.
    '';
  };

  options.permissions.network.uplink.enable = lib.mkOption {
    type = lib.types.bool;
    default = net.enable;
    defaultText = lib.literalExpression "permissions.network.enable";
    description = ''
      Allow LAN and Internet access through netkit. When disabled, only the host user can initiate
      connections over the pair, and only to granted ports. IPv4 and IPv6 replies still work.
      Automatic DNS and mDNS require an uplink. Hooks can configure other devices independently.
      `features.notifications.enable` and `features.open-uri.enable` follow this option by default.
    '';
  };

  options.permissions.network.mdns = lib.mkOption {
    type = lib.types.bool;
    default = net.uplink.enable;
    defaultText = lib.literalExpression "permissions.network.uplink.enable";
    description = ''
      Resolve `.local` names over the default uplink. Queries use the host address and UDP port 5353.
      The client in the sandbox must also listen on port 5353. Legacy unicast queries get no reply.
      The sandbox cannot advertise names on the LAN through this interface.
    '';
  };

  options.permissions.network.hooks = lib.mkOption {
    type = lib.types.attrsOf lib.types.pathInStore;
    default = { };
    example = lib.literalExpression ''{ mesh = "''${meshAddr}"; }'';
    description = ''
      Executables to configure the sandbox network before the app starts. The launcher runs them
      in name order (`10-mesh` before `20-routes`) after the NixOS start hooks and setup of eth0, if enabled.
      Use them to assign addresses and routes to devices moved in by `agent-sandbox.hooks.start`.

      Hooks have all capabilities in the sandbox network namespace and none on the host.
      Use absolute store paths for commands because the environment is empty.
      A failed hook displays a warning and startup continues.
    '';
  };

  options.nameservers = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    example = [ "192.168.1.1" ];
    description = ''
      IPv4 or IPv6 addresses for the sandbox's resolv.conf. Host loopback addresses are unreachable.
      Explicit addresses also work without an uplink if a hook configures a route to them.

      With an empty list and an uplink, the launcher tracks the default uplink's DNS servers through
      systemd-resolved or, if unavailable, NetworkManager. It ignores VPN and split DNS servers.
      Without an uplink or either service, an empty list disables DNS.
    '';
  };

  config = {
    build.storeRoots = [ bwrapHost ];
    build.launcherConfig = {
      inherit (config) nameservers;
      network = net.enable;
      hostOnly = net.enable && !net.uplink.enable;
      hooks = osHooks.start ++ osHooks.stop != [ ];
    };
    build.nixpak = [
      {
        bubblewrap.package = bwrapHost;
        # Off, nixpak binds neither the hosts nor the resolv.conf of the host into M1, whose /etc the FHS env shows at
        # /.host-etc. Its bwrap unshares the netns either way, and the bwrap helper joins that to the network.
        bubblewrap.network = lib.mkForce false;
        # The NetworkMonitor and ProxyResolver portals refuse an app whose /.flatpak-info doesn't share the network
        flatpak.sharedNamespaces = [ "network" ];
      }
    ];
    build.assertions = [
      {
        assertion = !net.uplink.enable || net.enable;
        message = "${ids.opt}permissions.network.uplink.enable requires permissions.network.enable";
      }
      {
        assertion = !net.mdns || net.uplink.enable;
        message = "${ids.opt}permissions.network.mdns requires permissions.network.uplink.enable";
      }
      {
        assertion = lib.all isIP config.nameservers;
        message = "${ids.opt}nameservers must be IP addresses: ${lib.concatStringsSep ", " (map builtins.toJSON config.nameservers)}";
      }
      {
        assertion = !nixpak.bubblewrap.network;
        message = "agent-sandbox.${sl.app.name}: the sandbox always gets its own netns with a netkit pair; ${
          if launcherName == null then "sandbox" else "launchers.${launcherName}.sandbox"
        } must not change bubblewrap.network";
      }
    ];
  };
}
