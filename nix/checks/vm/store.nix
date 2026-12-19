{
  stateDir,
  sandboxHome,
  ...
}:
''
  start_portal()
  workstation.succeed("mkdir /srv/project")
  launch()
  sandbox_pid = bwrap_info()["child-pid"]
  workstation.succeed("systemctl --user -M alice@ kill --kill-whom=main claude-desktop-app")

  with subtest("the launcher deletes a store dir the sandbox swapped for its own and syncs afresh"):
      workstation.wait_until_fails(f"test -e /proc/{sandbox_pid}", timeout=30)
      # The sandbox can do this from a nested namespace.
      as_alice("/run/current-system/sw/bin/sh -c 'cd ${stateDir}/nix && mv store store.orig && mkdir store'")
      start = workstation.succeed(
          "grep -oP '/nix/store/\\S+/bin/launcher start --config=\\S+\\.json'"
          " $(readlink -f /etc/profiles/per-user/alice/bin/claude-desktop)"
      ).strip()
      sync = start.replace(" start ", " store-sync ")
      out = as_alice(f"/run/current-system/sw/bin/sh -c '{sync} 2>&1'")
      assert "is deleted" in out and "Copying the sandbox closure" in out, out
      workstation.fail("test -e ${stateDir}/nix/store.orig")
      recorded = workstation.succeed("cat ${stateDir}/nix-store.id").strip()
      assert recorded == workstation.succeed("stat -c %d:%i ${stateDir}/nix/store").strip(), recorded

  with subtest("without a record of its store dir, the launcher deletes nix/ and syncs afresh"):
      # An install from before the launcher kept the record. A container made store/sub, owned by a subuid of alice.
      as_alice("/run/current-system/sw/bin/sh -c 'cd ${stateDir}/nix && mv store store.orig && mkdir store"
               " && touch store/planted && rm ${stateDir}/nix-store.id"
               " && PATH=$PATH:/run/wrappers/bin /run/current-system/sw/bin/unshare --map-auto --map-root-user"
               " /run/current-system/sw/bin/sh -c \"mkdir store/sub && touch store/sub/f && chown -R 1000:1000 store/sub\"'")
      owner = workstation.succeed("stat -c %u ${stateDir}/nix/store/sub/f").strip()
      assert owner != workstation.succeed("id -u alice").strip(), owner
      out = as_alice(f"/run/current-system/sw/bin/sh -c '{sync} 2>&1'")
      assert "is deleted" in out and "Copying the sandbox closure" in out, out
      workstation.fail("test -e ${stateDir}/nix/store/planted -o -e ${stateDir}/nix/store/sub -o -e ${stateDir}/nix/store.orig")
      recorded = workstation.succeed("cat ${stateDir}/nix-store.id").strip()
      assert recorded == workstation.succeed("stat -c %d:%i ${stateDir}/nix/store").strip(), recorded
      workstation.succeed("test -L ${stateDir}/nix/var/nix/gcroots/claude-desktop")
      out = as_alice(f"/run/current-system/sw/bin/sh -c '{sync} 2>&1'")
      assert out.strip() == "", out

  with subtest("--shell starts the app when it isn't running"):
      out = sandbox_shell("readlink /proc/self/ns/net")
      # --shell enters as soon as bwrap forks the app, which may not have logged yet.
      workstation.wait_until_succeeds("test $(wc -l <${sandboxHome}/stub-app.log) -ge 2", timeout=30)
      launches = workstation.succeed("cat ${sandboxHome}/stub-app.log").splitlines()
      assert len(launches) == 2, launches
      assert out.splitlines()[-1] == launches[1].split()[1], f"{out} {launches}"
      cg = workstation.succeed("systemctl --user -M alice@ show -P ControlGroup claude-desktop-app").strip()
      assert cg.endswith("/claude\\x2ddesktop.slice/claude-desktop-app.service"), cg
      assert workstation.succeed(f"cat '/sys/fs/cgroup{cg}/sandbox/app/cgroup.procs'").split(), f"nothing in {cg}/sandbox/app"

  with subtest("the chroot store at /nix-root sees the FHS env's glibc as it is, the default store its tmpfs"):
      import re
      # buildFHSEnv mounts a tmpfs on etc/ of its glibc, for ld.so.cache.
      etcs = [l.split()[4] for l in in_sandbox("cat /proc/self/mountinfo").splitlines()
              if re.fullmatch(r"/nix/store/[0-9a-z]{32}-glibc-[^/]+/etc", l.split()[4])]
      assert etcs, "no tmpfs on a glibc's etc/"
      glibc = etcs[0].removesuffix("/etc")
      assert "ld.so.cache" in in_sandbox(f"ls {glibc}/etc").split()
      # The nix of the host is in the sandbox closure, for claude-desktop-store-gc.
      nix = workstation.succeed("readlink -f /run/current-system/sw/bin/nix").strip().removesuffix("/nix")
      root = "--store 'local?root=/nix-root'"
      status, out = workstation.execute(sandbox_cmd(f"{nix}/nix-store --verify-path {glibc}") + " 2>&1")
      assert status != 0 and "modified" in out, out
      in_sandbox(f"{nix}/nix-store {root} --verify-path {glibc}")
      # $g in place of an interpolation: systemd-run expands ''${...} within a word.
      bash = in_sandbox("readlink -f /run/current-system/sw/bin/bash").strip()
      expr = (f'derivation {{ name = "glibc-etc"; system = builtins.currentSystem; builder = builtins.storePath "{bash}";'
              f' g = builtins.storePath "{glibc}"; args = [ "-c" "echo $g/etc/* >$out" ]; }}')
      out = in_sandbox(f"{nix}/nix {root} build --impure --no-link --print-out-paths --option substituters '''"
                       f" --expr {shlex.quote(expr)}").strip()
      etc = in_sandbox(f"cat {out}").strip()
      assert etc == f"{glibc}/etc/rpc", etc

  with subtest("Without nsdelegate, the sandbox's cgroup is read-only and there's no systemd --user, which the launch says"):
      def cgroup2_flags():
          return workstation.succeed("grep -m1 ' - cgroup2 ' /proc/self/mountinfo").split()[-1]
      flags = cgroup2_flags()
      assert "nsdelegate" in flags.split(","), flags
      workstation.succeed("systemctl --user -M alice@ stop claude-desktop-app")
      # Another cgroup2 mount without nsdelegate in the cgroup namespace of the host clears it for all mounts, as the
      # cilium mount at /run/cilium/cgroupv2 does.
      workstation.succeed("mkdir /run/test-cgroupv2 && mount -t cgroup2 none /run/test-cgroupv2")
      assert "nsdelegate" not in cgroup2_flags().split(","), cgroup2_flags()
      workstation.succeed("systemd-run --user -M alice@ --wait --pipe --quiet -- /etc/profiles/per-user/alice/bin/claude-desktop")
      workstation.wait_until_succeeds("test $(wc -l <${sandboxHome}/stub-app.log) -ge 3", timeout=300)
      workstation.wait_until_succeeds(
          "journalctl --namespace=claude-desktop -p warning _SYSTEMD_USER_UNIT=claude-desktop-app.service | grep -q 'cgroup2 is mounted without nsdelegate'",
          timeout=30)
      workstation.succeed("systemctl --user -M alice@ is-active claude-desktop-app")
      top = [l.split() for l in in_sandbox("cat /proc/self/mountinfo").splitlines() if l.split()[4] == "/sys/fs/cgroup"][-1]
      assert "ro" in top[5].split(","), top
      status, out = workstation.execute(sandbox_cmd("sh -c 'mkdir /sys/fs/cgroup/x'") + " 2>&1")
      assert status != 0, out
      fresh_cgroup2_mount(in_sandbox, f"/sys/fs/cgroup{cg}")
      assert "No systemd --user" in workstation.succeed(
          "journalctl --namespace=claude-desktop_sandbox --no-pager -o cat -t claude-desktop")
      status, out = workstation.execute(sandbox_cmd("systemd-run --user --scope true") + " 2>&1")
      assert status != 0, out
      workstation.succeed("umount /run/test-cgroupv2")
      warning = workstation.succeed("journalctl --namespace=claude-desktop _SYSTEMD_USER_UNIT=claude-desktop-app.service | grep -o \"'mount -o [^']*'\"")
      workstation.succeed(warning.strip().splitlines()[-1].strip("'"))
      assert cgroup2_flags() == flags, f"{cgroup2_flags()}, was {flags}"

  with subtest("an app that asks to be started again gets the whole sandbox again, at its pid"):
      before = workstation.succeed("cat ${sandboxHome}/stub-app.log").splitlines()
      unit = "systemctl --user -M alice@ show -P NRestarts claude-desktop-app"
      restarts = int(workstation.succeed(unit).strip())
      as_alice("/run/current-system/sw/bin/touch ${sandboxHome}/stub-relaunch")
      workstation.succeed("systemctl --user -M alice@ stop claude-desktop-app")
      workstation.succeed("systemd-run --user -M alice@ --wait --pipe --quiet -- /etc/profiles/per-user/alice/bin/claude-desktop")
      workstation.wait_until_succeeds(f"test $(wc -l <${sandboxHome}/stub-app.log) -ge {len(before) + 2}", timeout=300)
      workstation.wait_until_succeeds("systemctl --user -M alice@ -q is-active claude-desktop-app", timeout=60)
      assert int(workstation.succeed(unit).strip()) == restarts + 1, workstation.succeed(unit)
      first, second = [l.split() for l in workstation.succeed("cat ${sandboxHome}/stub-app.log").splitlines()[-2:]]
      # Namespace inode numbers may repeat: the kernel hands those a sandbox freed to the next one.
      assert first[0] == second[0] == before[-1].split()[0], f"{first} {second}"
      workstation.fail("test -e ${sandboxHome}/stub-relaunch")
      host = workstation.succeed("journalctl --namespace=claude-desktop --no-pager -o cat _SYSTEMD_USER_UNIT=claude-desktop-app.service")
      assert "The app asked to be started again" in host and "Starting the app again, as it asked" in host, host
      assert "ended with an error" not in host.split("The app asked to be started again")[-1], host
      workstation.fail("test -e /run/user/1000/agent-sandbox/claude-desktop-app.service.relaunch")
      workstation.fail("test -e /run/user/1000/agent-sandbox/claude-desktop-app.service.vars")
      assert in_sandbox("readlink /proc/self/ns/net").strip() == second[1]
''
