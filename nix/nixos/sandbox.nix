{ self }:
{
  lib,
  config,
  pkgs,
  ...
}:
let
  sandboxesOf = u: lib.filter (s: s.enable) (u.agent-sandbox.sandboxes or [ ]);
  users = lib.attrNames (
    lib.filterAttrs (_: u: sandboxesOf u != [ ]) (config.home-manager.users or { })
  );
  inUsersGroup =
    name:
    let
      u = config.users.users.${name};
    in
    u.group == "users"
    || lib.elem "users" u.extraGroups
    || lib.elem name config.users.groups.users.members;
  journals = lib.unique (
    lib.concatMap (
      u:
      lib.concatMap (s: [ s.journal ] ++ lib.optional (s.sandboxJournal != null) s.sandboxJournal) (
        sandboxesOf config.home-manager.users.${u}
      )
    ) users
  );
  hasSubIds =
    name:
    let
      u = config.users.users.${name};
    in
    u.autoSubUidGidRange || (u.subUidRanges != [ ] && u.subGidRanges != [ ]);
in
{
  imports = [
    (import ./network.nix { inherit self; })
    (import ./hooks.nix { inherit self; })
  ];

  options.agent-sandbox.delegateCpuset = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = ''
      Delegate the cpuset controller to the user manager of every user, and so to the sandboxes, beside the pids,
      memory and cpu controllers that user@.service delegates. k3s and kubelet refuse to start without it. A sandbox
      can then narrow the CPUs and memory nodes of its subtree to a subset of those of its parent. It can't make a
      partition, which would take CPUs from the rest of the machine: that needs ancestors it can't write
      (cgroup-v2.rst of the kernel, Cpuset).
    '';
  };

  config = lib.mkIf (users != [ ]) {
    # A list of controllers in a drop-in adds to those of user@.service (systemd.resource-control(5), Delegate=)
    systemd.services."user@".serviceConfig.Delegate =
      lib.mkIf config.agent-sandbox.delegateCpuset "cpuset";
    agent-sandbox.network.enable = true;
    # setgid sandbox-uplink for the pinned maps. The wrapper module ignores setgid on a wrapper with capabilities, so
    # it goes in permissions.
    # Anyone who runs it gets the group, so the helper itself refuses callers outside group users: a caller gives
    # their own namespaces a network outside the host firewall
    security.wrappers.netns-netkit = {
      source = lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.netns-netkit;
      capabilities = "cap_net_admin,cap_bpf+ep";
      owner = "root";
      group = "sandbox-uplink";
      permissions = "u+rx,g+xs,o+x";
    };
    # The launcher binds these directories into the sandbox, so they must exist before journald first starts
    systemd.targets.sockets.wants = map (j: "systemd-journald@${j}.socket") journals;
    systemd.tmpfiles.rules = map (j: "d /var/log/journal/%m.${j} 2755 root systemd-journal - -") journals;
    assertions = lib.concatMap (name: [
      {
        assertion = inUsersGroup name;
        message = "agent-sandbox: ${name} enables a sandbox but isn't in group users, which netns-netkit is limited to. Add users to users.users.${name}.extraGroups.";
      }
      {
        assertion = hasSubIds name;
        message = "agent-sandbox: ${name} enables a sandbox but has no subordinate uid and gid range, which the sandbox maps into its user namespace. Set users.users.${name}.autoSubUidGidRange, or subUidRanges and subGidRanges.";
      }
    ]) users;
  };
}
