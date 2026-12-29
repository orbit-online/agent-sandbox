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
      Join the netns of the sandbox to the network (netkit pair, DNS, `port` grants of the permissions broker). Off,
      the sandbox keeps a netns of its own with `lo` alone, for local models say: it reaches servers of the host only
      through host sockets of the permissions broker. `permissions.network.hooks` still run, and what they set up for
      a device that `agent-sandbox.hooks.start` moved in is then the only network. For a link with port grants alone, leave this on and turn off
      `permissions.network.uplink.enable`.
    '';
  };

  options.permissions.network.uplink.enable = lib.mkOption {
    type = lib.types.bool;
    default = net.enable;
    defaultText = lib.literalExpression "permissions.network.enable";
    description = ''
      Allow the sandbox to reach the LAN and Internet through the netkit pair. Off, only the host user can
      open connections through the pair, to granted ports. Both address families have routes for replies even
      without a host uplink. No automatic DNS or mDNS. Devices added by hooks are independent.
      `features.notifications.enable` and `features.open-uri.enable` follow this option by default.
    '';
  };

  options.permissions.network.mdns = lib.mkOption {
    type = lib.types.bool;
    default = net.uplink.enable;
    defaultText = lib.literalExpression "permissions.network.uplink.enable";
    description = ''
      mDNS (`.local` names) in the sandbox: queries go out of the uplink with the default route, from the address
      of the host and port 5353, and the responses on the LAN come in, to a querier on port 5353 in the sandbox (avahi,
      say; a legacy unicast query from another port gets no answer). Responses, probes and announcements of the sandbox stay in,
      so the sandbox claims no names on the LAN.
    '';
  };

  options.permissions.network.hooks = lib.mkOption {
    type = lib.types.attrsOf lib.types.pathInStore;
    default = { };
    example = lib.literalExpression ''{ mesh = "''${meshAddr}"; }'';
    description = ''
      Executables the launcher runs in the netns of the sandbox, by a name of your choosing, as the owner of its user
      namespace (all capabilities over the netns, none on the host), once `eth0` is up (there is none without
      `permissions.network.enable`) and `agent-sandbox.hooks.start` of the NixOS module ran, before the app starts:
      addresses and routes for devices such a hook moved in.
      They run one after the other in the order of their names (`10-mesh` before `20-routes`). With an empty
      environment, so a hook names what it runs by its store path. A hook that fails starts the sandbox without what
      it does, after a warning on the splash.
    '';
  };

  options.nameservers = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    example = [ "192.168.1.1" ];
    description = ''
      The DNS servers of the sandbox, IPv4 or IPv6 addresses, which each launch writes to its resolv.conf. Empty: the
      launcher follows systemd-resolved on the host, or NetworkManager without it, and gives the sandbox the servers
      of the uplink with the default route, none of a VPN or of split DNS; with neither, the sandbox has no DNS. The
      sandbox reaches a server through the uplinks only: a resolver of the host, on 127.0.0.53 say, is out of reach.
      Without `permissions.network.uplink.enable` the listed servers are written all the same, for a device that a hook
      brings, and an empty list leaves the sandbox without DNS.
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
