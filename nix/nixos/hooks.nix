{ self }:
{
  lib,
  config,
  pkgs,
  ...
}:
let
  cfg = config.agent-sandbox.hooks;
  capabilities = [
    "CAP_CHOWN"
    "CAP_DAC_OVERRIDE"
    "CAP_DAC_READ_SEARCH"
    "CAP_FOWNER"
    "CAP_FSETID"
    "CAP_KILL"
    "CAP_SETGID"
    "CAP_SETUID"
    "CAP_SETPCAP"
    "CAP_LINUX_IMMUTABLE"
    "CAP_NET_BIND_SERVICE"
    "CAP_NET_BROADCAST"
    "CAP_NET_ADMIN"
    "CAP_NET_RAW"
    "CAP_IPC_LOCK"
    "CAP_IPC_OWNER"
    "CAP_SYS_MODULE"
    "CAP_SYS_RAWIO"
    "CAP_SYS_CHROOT"
    "CAP_SYS_PTRACE"
    "CAP_SYS_PACCT"
    "CAP_SYS_ADMIN"
    "CAP_SYS_BOOT"
    "CAP_SYS_NICE"
    "CAP_SYS_RESOURCE"
    "CAP_SYS_TIME"
    "CAP_SYS_TTY_CONFIG"
    "CAP_MKNOD"
    "CAP_LEASE"
    "CAP_AUDIT_WRITE"
    "CAP_AUDIT_CONTROL"
    "CAP_SETFCAP"
    "CAP_MAC_OVERRIDE"
    "CAP_MAC_ADMIN"
    "CAP_SYSLOG"
    "CAP_WAKE_ALARM"
    "CAP_BLOCK_SUSPEND"
    "CAP_AUDIT_READ"
    "CAP_PERFMON"
    "CAP_BPF"
    "CAP_CHECKPOINT_RESTORE"
  ];
  hookType = lib.types.submodule {
    options = {
      path = lib.mkOption {
        type = lib.types.pathInStore;
        description = "The executable, a store path: sandbox-hooks refuses one that isn't a file of root.";
      };
      capabilities = lib.mkOption {
        type = lib.types.listOf (lib.types.enum capabilities);
        default = [ ];
        example = [ "CAP_NET_ADMIN" ];
        description = "The only capabilities the hook holds on the host.";
      };
    };
  };
  phase =
    when: args:
    lib.mkOption {
      type = lib.types.listOf hookType;
      default = [ ];
      description = ''
        Hooks that the launcher of every sandbox of every user runs ${when}, in order, as `<hook> ${args}`, where
        `<sandbox>` is `<app>[-<launcher>]` (`claude-desktop` for the default launcher of Claude Desktop). A hook runs
        with the capabilities it declares, the uid of the user, group `sandbox-hooks` as its gids, an empty environment
        and `/` as its directory, and is killed after 30 seconds. A hook that fails is logged${
          lib.optionalString (
            args != "stop <uid> <sandbox>"
          ) ", and the sandbox starts without what it does after a warning on the splash"
        }.
      '';
    };
  all = cfg.start ++ cfg.stop;
  caps = lib.unique (lib.concatMap (h: h.capabilities) all);
in
{
  options.agent-sandbox.hooks = {
    start = phase "once the network namespace of the sandbox has its netkit pair and addresses (a launcher with `permissions.network.enable` off has neither), before the app starts and before the `permissions.network.hooks` of the launcher, with that network namespace on fd 3 (`ip link set <dev> netns /proc/self/fd/3`)" "start <uid> <sandbox>";
    stop = phase "after the sandbox ended" "stop <uid> <sandbox>";
  };

  config = lib.mkMerge [
    # Also without hooks: a consumer gives files to the group (keys a hook reads) before it configures a hook
    (lib.mkIf config.agent-sandbox.network.enable { users.groups.sandbox-hooks = { }; })
    (lib.mkIf (all != [ ] && config.agent-sandbox.network.enable) {
      environment.etc."agent-sandbox/hooks.json".text = builtins.toJSON (
        lib.mapAttrs (
          _:
          map (h: {
            inherit (h) path capabilities;
          })
        ) { inherit (cfg) start stop; }
      );
      # setgid in permissions, as for netns-netkit
      security.wrappers.sandbox-hooks = {
        source = lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.sandbox-hooks;
        capabilities =
          lib.optionalString (caps != [ ])
            "${lib.concatMapStringsSep "," lib.toLower caps}+ep";
        owner = "root";
        group = "sandbox-hooks";
        permissions = "u+rx,g+xs,o+x";
      };
    })
  ];
}
