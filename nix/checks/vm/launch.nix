{
  pkgs,
  gdbus,
  dbusProxy,
  stateDir,
  sandboxHome,
  routerIP,
  routerIP6,
  internet4,
  internet6,
  workstationIP,
  ...
}:
''
  # No 127.0.0.1: in the sandbox it is its own lo. The route_localnet case below covers the loopback of the host.
  host_only = ["${workstationIP}:80", "10.99.0.1:80"]
  with subtest("host-only targets answer on the host"):
      workstation.succeed("ip link add dummy0 type dummy && ip addr add 10.99.0.1/24 dev dummy0 && ip link set dummy0 up")
      for t in host_only:
          workstation.succeed(f"curl -sf http://{t}/")

  netkit = "/run/wrappers/bin/netns-netkit"
  with subtest("setcap wrapper"):
      workstation.succeed(f"getcap {netkit} | grep -q cap_net_admin,cap_bpf=ep")
      assert workstation.succeed(f"stat -c '%A %U %G' {netkit}").strip() == "-r-x--s--x root sandbox-uplink"
      status, out = as_user("nobody", f"{netkit} up --name=claude-desktop 1")
      assert status != 0 and "Only members of group users may run netns-netkit" in out, f"nobody ran the wrapper: {status} {out}"

  # c parses as a keyfile, so gsettings would carry its group into the keyfile of the sandbox.
  victims = {"a": "secret-a", "b": "secret-b", "c": "[secret-c]", "json": '{"secret": 1}'}
  planted = {
      "${sandboxHome}/.config/user-dirs.dirs": "a",
      "${sandboxHome}/.config/resolv.conf": "new",
      "${sandboxHome}/.config/glib-2.0/settings/keyfile": "c",
      # The default launcher binds ~/.config/Claude from the host.
      "/home/alice/.config/Claude/claude_desktop_config.json": "json",
      "/home/alice/.config/Claude/claude_desktop_config.json.tmp": "b",
  }

  def victims_untouched():
      for name, content in victims.items():
          got = workstation.succeed(f"cat /home/alice/victim-{name}").strip()
          assert got == content, f"victim-{name} holds {got!r}"
      workstation.fail("test -e /home/alice/victim-new")
      assert workstation.succeed("ls -A /home/alice/victim-store") == "", "the store sync wrote to the host"

  with subtest("the launcher doesn't follow links the sandbox planted in its state"):
      for name, content in victims.items():
          as_alice(f"/run/current-system/sw/bin/sh -c {shlex.quote(f'echo {shlex.quote(content)} >/home/alice/victim-{name}')}")
      as_alice("/run/current-system/sw/bin/mkdir -p /home/alice/victim-store ${stateDir}/nix ${sandboxHome}/.config/glib-2.0/settings /home/alice/.config/Claude")
      for link, name in planted.items():
          as_alice(f"/run/current-system/sw/bin/ln -s /home/alice/victim-{name} {link}")
      as_alice("/run/current-system/sw/bin/ln -s /home/alice/victim-store ${stateDir}/nix/store")
      status, out = workstation.execute(
          "systemd-run --user -M alice@ --wait --pipe --quiet -p RuntimeMaxSec=600"
          " -- /etc/profiles/per-user/alice/bin/claude-desktop 2>&1"
      )
      assert status != 0 and "nix/store is a link" in out, f"{status} {out}"
      victims_untouched()
      as_alice("/run/current-system/sw/bin/rm ${stateDir}/nix/store")

  with subtest("launch"):
      start_portal()
      status, out = workstation.execute(
          "systemd-run --user -M alice@ --wait --pipe --quiet -p RuntimeMaxSec=600"
          " -- /etc/profiles/per-user/alice/bin/claude-desktop 2>&1"
      )
      assert status != 0 and "Bind source /srv/project is missing" in out, f"{status} {out}"
      workstation.succeed("mkdir /srv/project")
      # L17: another user made the name of the scratchpad first in the /tmp of the host.
      as_alice(f"/run/current-system/sw/bin/rm -rf {scratchpad}")
      status, out = as_bob(f"mkdir {scratchpad}")
      assert status == 0, out
      status, out = workstation.execute(
          "systemd-run --user -M alice@ --wait --pipe --quiet -p RuntimeMaxSec=600"
          " -- /etc/profiles/per-user/alice/bin/claude-desktop 2>&1"
      )
      assert status != 0 and f"{scratchpad} is a directory of uid" in out, f"{status} {out}"
      workstation.fail("test -e ${sandboxHome}/stub-app.log")
      status, out = as_bob(f"rmdir {scratchpad}")
      assert status == 0, out
      # A link the sandbox put in the middle of a bind's source, in its home: the attach refuses it, the launcher says
      # why, and the app never runs.
      as_alice("/run/current-system/sw/bin/ln -s /home/alice/victim-a ${sandboxHome}/inner")
      status, out = workstation.execute(
          "systemd-run --user -M alice@ --wait --pipe --quiet -p RuntimeMaxSec=600"
          " -- /etc/profiles/per-user/alice/bin/claude-desktop 2>&1"
      )
      assert status != 0 and "didn't start" in out and "${sandboxHome}/inner is a link" in out, f"{status} {out}"
      workstation.fail("test -e ${sandboxHome}/stub-app.log")
      # One at the last name of the source is mounted as the link.
      as_alice("/run/current-system/sw/bin/rm ${sandboxHome}/inner")
      as_alice("/run/current-system/sw/bin/mkdir ${sandboxHome}/inner")
      as_alice("/run/current-system/sw/bin/ln -s /home/alice/victim-a ${sandboxHome}/inner/x")
      app_pid, app_netns, app_mntns, app_pidns, app_caps, app_bus = launch()
      workstation.succeed("test -L /home/alice/.local/share/agent-sandbox/claude-desktop/nix/var/nix/gcroots/claude-desktop")
      workstation.succeed("test -d /home/alice/.claude")
      assert in_sandbox(f"readlink /proc/{app_pid}/cwd").strip() == "/home/alice", "the app doesn't start in its home"
      assert app_bus == "1", f"the app (pid {app_pid}) didn't get StatusNotifierItem-{app_pid}-1: {app_bus}"
      assert app_caps == "0000000000000000", f"the app has capabilities {app_caps}"
      assert app_netns != as_alice("/run/current-system/sw/bin/readlink /proc/self/ns/net").strip(), "the app runs in the host's netns"

  with subtest("identity: the hostname, machine id, passwd and group of the sandbox, the last two over the links of the FHS env"):
      host_id = workstation.succeed("cat /etc/machine-id").strip()
      own_id = in_sandbox("cat /etc/machine-id").strip()
      assert own_id == workstation.succeed("cat ${stateDir}/etc/machine-id").strip() and own_id != host_id, (own_id, host_id)
      assert in_sandbox("cat /proc/sys/kernel/hostname").strip() == "claude-desktop"
      tops = top_mounts(in_sandbox)
      [asar] = [p for p in tops if p.endswith("/lib/claude-desktop/resources/app.asar")]
      for path in [asar, "/run/current-system/sw", *("/etc/agent-sandbox/" + f for f in ["core.memo", "app.memo", "launcher.memo", "environment.md"])]:
          assert "ro" in tops[path]["opts"], (path, tops.get(path))
      in_sandbox("grep -aqF 'com.anthropic.Claude.desktop' " + asar)
      for f in ["hostname", "hosts", "machine-id", "passwd", "group"]:
          assert "ro" in tops[f"/etc/{f}"]["opts"], (f, tops.get(f"/etc/{f}"))
      in_sandbox("test -f /etc/passwd -a ! -L /etc/passwd -a -f /etc/group -a ! -L /etc/group")
      passwd = in_sandbox("cat /etc/passwd").splitlines()
      assert passwd == [
          "root:x:0:0::/root:/run/current-system/sw/bin/bash",
          "alice:x:1000:100::/home/alice:/run/current-system/sw/bin/bash",
          "nobody:x:65534:65534::/var/empty:/run/current-system/sw/bin/nologin",
      ], passwd
      group = in_sandbox("cat /etc/group").splitlines()
      assert group[0] == "root:x:0:" and "users:x:100:" in group and group[-1] == "nogroup:x:65534:", group
      assert in_sandbox("id -un").strip() == "alice" and in_sandbox("id -gn").strip() == "users"
      workstation.fail(sandbox_cmd("id bob"))
      # D-Bus through the proxy with a machine id other than the host's.
      in_sandbox(f"{gdbus} call --session --dest org.freedesktop.portal.Desktop --object-path /org/freedesktop/portal/desktop"
                 " --method org.freedesktop.portal.Settings.ReadOne org.freedesktop.appearance color-scheme")

  with subtest("D-Bus through our proxy reaches the portal's notifications and OpenURI and the tray's calls, nothing else"):
      def bus_call(dest, path, method, *args):
          q = " ".join(shlex.quote(a) for a in args)
          return workstation.execute(sandbox_cmd(
              f"{gdbus} call --session --dest {dest} --object-path {path} --method {method} {q}"
          ) + " 2>&1")

      in_sandbox("notify-send hello-portal")
      workstation.wait_until_succeeds("grep -q hello-portal /run/user/1000/fake-portal-notifications", timeout=30)
      status, out = bus_call("org.freedesktop.Notifications", "/org/freedesktop/Notifications",
                             "org.freedesktop.Notifications.Notify", "test", "uint32 0", "", "summary", "body",
                             "@as []", "@a{sv} {}", "int32 -1")
      assert status != 0 and "uint32 7" not in out, f"Notify on the notification server: {status} {out}"
      shell = as_alice(f"{gdbus} call --session --dest org.freedesktop.DBus --object-path /org/freedesktop/DBus"
                       " --method org.freedesktop.DBus.GetNameOwner org.freedesktop.Notifications").split("'")[1]
      status, out = bus_call("org.kde.klipper", "/klipper", "org.kde.klipper.klipper.getClipboardContents")
      assert status != 0 and "secret" not in out, f"the clipboard by its name: {status} {out}"
      status, out = bus_call(shell, "/klipper", "org.kde.klipper.klipper.getClipboardContents")
      assert status != 0 and "secret" not in out, f"the clipboard through {shell}: {status} {out}"
      status, out = bus_call("org.freedesktop.Notifications", "/klipper", "org.kde.klipper.klipper.getClipboardContents")
      assert status != 0 and "secret" not in out, f"the clipboard through the notification name: {status} {out}"
      status, out = bus_call("org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher",
                             "org.freedesktop.DBus.Properties.Get", "org.kde.StatusNotifierWatcher",
                             "IsStatusNotifierHostRegistered")
      assert status == 0 and "true" in out, f"IsStatusNotifierHostRegistered: {status} {out}"
      status, out = bus_call("org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher",
                             "org.kde.StatusNotifierWatcher.RegisterStatusNotifierItem",
                             f"org.freedesktop.StatusNotifierItem-{app_pid}-1")
      assert status == 0, f"RegisterStatusNotifierItem: {status} {out}"
      items = as_alice(f"{gdbus} call --session --dest org.kde.StatusNotifierWatcher --object-path"
                       " /StatusNotifierWatcher --method org.freedesktop.DBus.Properties.Get"
                       " org.kde.StatusNotifierWatcher RegisteredStatusNotifierItems")
      assert f"StatusNotifierItem-{app_pid}-1" in items, items
      status, out = bus_call("org.kde.StatusNotifierWatcher", "/kded", "org.kde.kded6.unloadModule", "x")
      assert status != 0 and "true" not in out, f"kded's other object: {status} {out}"
      # The portal names the app by the process that calls it: the proxy, which runs in the nixpak wrapper with the
      # /.flatpak-info of the app.
      in_sandbox("xdg-open https://example.test/from-the-sandbox")
      workstation.wait_until_succeeds("grep -q from-the-sandbox /run/user/1000/fake-portal-uris", timeout=30)
      opened = json.loads(workstation.succeed("grep from-the-sandbox /run/user/1000/fake-portal-uris"))
      assert opened["app"] == "com.anthropic.Claude", f"the portal saw the caller as {opened}"
      # A launch with the default path finds xdg-open in /usr/bin of the FHS env.
      in_sandbox("env -u PATH xdg-open https://example.test/no-path")
      workstation.wait_until_succeeds("grep -q no-path /run/user/1000/fake-portal-uris", timeout=30)
      # No rule lists SchemeSupported.
      status, out = bus_call("org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop",
                             "org.freedesktop.portal.OpenURI.SchemeSupported", "https", "@a{sv} {}")
      assert status != 0 and "AccessDenied" in out, f"OpenURI.SchemeSupported: {status} {out}"
      workstation.fail("grep -q scheme /run/user/1000/fake-portal-uris")
      status, out = bus_call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus.GetNameOwner",
                             "org.kde.klipper")
      assert status != 0 and "NameHasNoOwner" in out, f"GetNameOwner org.kde.klipper: {status} {out}"
      status, out = bus_call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus.ListNames")
      assert status == 0 and "org.freedesktop.portal.Desktop" in out and "org.kde.klipper" not in out, f"ListNames: {out}"
      proxies = workstation.succeed("pgrep -u alice -x dbus-proxy").split()
      assert len(proxies) == 1, f"proxies: {proxies}"
      exe = workstation.succeed(f"readlink /proc/{proxies[0]}/exe").strip()
      assert exe == "${dbusProxy}/bin/dbus-proxy", f"the D-Bus proxy runs {exe}"

  with subtest("the launcher's journal namespaces: the host side's by name and priority, which the sandbox reads but can't write to, and the sandbox's"):
      def host_journal(ns, args):
          return workstation.succeed(f"journalctl --namespace={ns} --no-pager -o cat {args}")
      workstation.wait_until_succeeds(
          "journalctl --namespace=claude-desktop --no-pager -o cat -t dbus-proxy -p warning | grep -q member=getClipboardContents",
          timeout=30)
      assert "time=" not in host_journal("claude-desktop", "-t dbus-proxy -p warning"), "slog's time in the journal"
      # The app writes under the name the launcher logs under, so only the namespace tells them apart. It writes from
      # its scope of the systemd --user inside.
      assert "agent-sandbox: ready" in host_journal("claude-desktop_sandbox", "-t claude-desktop")
      app_cgroup = host_journal("claude-desktop_sandbox", "--output-fields=_SYSTEMD_CGROUP -t claude-desktop -n 1").strip()
      assert app_cgroup.endswith("/claude-desktop-app.service/sandbox/user/app.slice/claude-desktop.scope"), app_cgroup
      assert "agent-sandbox: ready" not in host_journal("claude-desktop", "")
      launcher = host_journal("claude-desktop", "-t claude-desktop")
      timeline = host_journal("claude-desktop", "-o short-precise -t claude-desktop -t dbus-proxy -g 'Step|Started|Listening'")
      for step in ["sandbox", "network"]:
          assert f"level=INFO msg=Step step={step}" in launcher, timeline
      started = [l for l in launcher.splitlines() if l.startswith("level=INFO msg=Started ")]
      assert started and all(f" {s}=" in started[-1] for s in ["prepared", "proxy", "sandbox", "network", "ready"]), timeline
      assert "level=INFO msg=Listening " in host_journal("claude-desktop", "-t dbus-proxy"), "no Listening from the proxy"
      sandbox_steps = [l for l in host_journal("claude-desktop_sandbox", "").splitlines() if "msg=Step" in l]
      assert not sandbox_steps, f"steps in the sandbox's namespace: {sandbox_steps}"
      in_sandbox("logger -t probe-in hello-from-inside")
      in_sandbox("systemd-cat -t probe-cat echo hello-from-cat")
      workstation.wait_until_succeeds(sandbox_cmd("journalctl --no-pager -o cat -t probe-in -t probe-cat") + " | grep -c hello-from | grep -qx 2", timeout=30)
      status, out = workstation.execute(sandbox_cmd("systemd-cat --namespace=claude-desktop echo forged") + " 2>&1")
      assert status != 0, out
      assert "forged" not in host_journal("claude-desktop", "")
      assert not host_journal("claude-desktop", "-t probe-in").strip()
      # The sandbox reads the namespace of the host side through the ACL of the user journal file.
      assert "member=getClipboardContents" in in_sandbox("journalctl --namespace=claude-desktop --no-pager -o cat -t dbus-proxy -p warning")
      out = sorted(in_sandbox("ls /var/log/journal").split())
      assert out == [own_id, own_id + ".claude-desktop"], out
      cgroup = workstation.succeed(
          "journalctl --namespace=claude-desktop_sandbox --no-pager -o cat --output-fields=_SYSTEMD_CGROUP -t probe-in -n 1").strip()
      assert cgroup.endswith("/claude-desktop-app.service/sandbox/app"), cgroup

  with subtest("a journal of the sandbox's own: journald as alice in its systemd --user, /dev/log, the output of the app from its first line, kept in the state dir across a restart, whose ready line ends no later start, nothing of the journald of the host"):
      offline_state = "/home/alice/.local/share/agent-sandbox/claude-desktop-offline"
      def offline_cmd(cmd):
          return alice_cmd(f"/etc/profiles/per-user/alice/bin/claude-desktop-offline --exec {cmd}")
      def in_offline(cmd):
          return workstation.succeed(offline_cmd(cmd))
      probes = offline_cmd("journalctl --no-pager -o cat -t probe-log -t probe-cat") + " | grep -c hello-from | grep -qx 2"
      launch("claude-desktop-offline", f"{offline_state}/home")
      offline_id = in_offline("cat /etc/machine-id").strip()
      assert in_offline("readlink /dev/log").strip() == "/run/systemd/journal/dev-log"
      in_offline("logger -t probe-log hello-from-dev-log")
      in_offline("systemd-cat -t probe-cat echo hello-from-cat")
      workstation.wait_until_succeeds(probes, timeout=30)
      journald = in_offline("systemctl --user show -P MainPID claude-desktop-journald").strip()
      status = in_offline(f"cat /proc/{journald}/status")
      fields = dict(l.split(":", 1) for l in status.splitlines() if ":" in l)
      assert fields["Uid"].split()[0] == "1000" and int(fields["CapEff"], 16) == 0, status
      assert in_offline("ls /var/log/journal").split() == [offline_id]
      assert workstation.succeed(f"ls {offline_state}/journal").split() == [offline_id]
      workstation.succeed(f"test -z \"$(find {offline_state}/journal ! -user alice)\"")
      hostname = in_offline("journalctl --no-pager -o cat --output-fields=_HOSTNAME -t probe-log -n 1").strip()
      assert hostname == "claude-desktop-offline", hostname
      workstation.fail("systemctl is-active systemd-journald@claude-desktop-offline_sandbox.socket")
      assert "claude-desktop-offline_sandbox" not in workstation.succeed("systemctl show -P Wants sockets.target")
      workstation.fail("ls -d /var/log/journal/*.claude-desktop-offline_sandbox")
      host = workstation.succeed("journalctl --namespace=claude-desktop-offline --no-pager -o cat")
      assert "level=INFO msg=Step step=sandbox" in host and "agent-sandbox: ready" not in host, host
      app_lines = offline_cmd("journalctl --no-pager -o cat -t claude-desktop-offline")
      # The first line of the stub, and its ready line, which ended the splash from there
      workstation.wait_until_succeeds(f"{app_lines} | grep -qx stub-app-start-claude-desktop-offline", timeout=30)
      workstation.succeed(f"{app_lines} | grep -qx 'agent-sandbox: ready'")
      workstation.succeed("journalctl --namespace='*' --no-pager -o cat >/tmp/host-journals"
                          " && grep -q 'msg=Step step=sandbox' /tmp/host-journals"
                          " && ! grep -qx stub-app-start-claude-desktop-offline /tmp/host-journals")
      workstation.succeed("systemctl --user -M alice@ stop claude-desktop-offline-app")
      as_alice(f"/run/current-system/sw/bin/rm {offline_state}/home/stub-app.log")
      # L18: the ready line of the first run in the kept journal doesn't end the start, which waits for the app's, 5 s
      # after the app wrote its line to stub-app.log.
      as_alice(f"/run/current-system/sw/bin/touch {offline_state}/home/stub-slow-ready")
      launch("claude-desktop-offline", f"{offline_state}/home")
      now, logged = map(float, workstation.succeed(f"date +%s.%N; stat -c %.9Y {offline_state}/home/stub-app.log").split())
      assert now - logged >= 4, f"started {now - logged:.1f} s after the app, before its ready line"
      workstation.wait_until_succeeds(probes, timeout=30)
      assert workstation.succeed(f"{app_lines} | grep -cx 'agent-sandbox: ready'").strip() == "2"
      workstation.succeed("systemctl --user -M alice@ stop claude-desktop-offline-app")
      as_alice(f"/run/current-system/sw/bin/rm {offline_state}/home/stub-app.log")

  with subtest("the launch replaced the planted links and left alice's files alone"):
      victims_untouched()
      for link in planted:
          if not link.endswith(".tmp"):
              workstation.succeed(f"test -f {link} && test ! -L {link}")
      config = workstation.succeed("cat /home/alice/.config/Claude/claude_desktop_config.json")
      assert "secret" not in config and "mcpServers" in config, config
      theme = workstation.succeed("cat ${sandboxHome}/.config/glib-2.0/settings/keyfile")
      assert "secret" not in theme and "gtk-theme" in theme, theme
      workstation.succeed("grep -qx 'XDG_DOWNLOAD_DIR=\"$HOME/Downloads\"' ${sandboxHome}/.config/user-dirs.dirs")
      # Host-side processes that join the mount namespace run binaries from /nix/store. A mount of its own makes a
      # rename fail with EBUSY.
      status, out = workstation.execute(sandbox_cmd("mv /nix/store /nix/store.moved") + " 2>&1")
      assert status != 0 and "busy" in out, f"{status} {out}"

  with subtest("Claude Code's temp dir is bound from the host"):
      in_sandbox("touch /tmp/claude-1000/probe")
      workstation.succeed(f"test -e {scratchpad}/probe")
      assert workstation.succeed(f"stat -c %a:%U {scratchpad}").strip() == "700:alice"

  with subtest("the root is read-only, the mounts on it aren't"):
      status, out = workstation.execute(sandbox_cmd("mkdir /probe") + " 2>&1")
      assert status != 0 and "Read-only file system" in out, f"{status} {out}"
      out = sandbox_shell("mkdir /probe 2>&1; echo $?")
      assert "Read-only file system" in out and out.split()[-1] != "0", out
      # The kernel locks the read-only flag of a mount in a nested user namespace.
      status, out = workstation.execute(
          sandbox_cmd("unshare --user --map-root-user --mount mount -o remount,bind,rw /") + " 2>&1"
      )
      assert status != 0, out
      in_sandbox("sh -ec " + shlex.quote(
          "for d in /tmp /etc /run /var /home/alice /tmp/claude-1000 /nix/var; do touch $d/rw-probe; rm $d/rw-probe; done"))
      # Made on the root only to hold a mount.
      for d in ["/home", "/srv"]:
          status, out = workstation.execute(sandbox_cmd(f"mkdir {d}/probe") + " 2>&1")
          assert status != 0 and "Read-only file system" in out, f"{d}: {status} {out}"

  with subtest("the launcher's mounts land where the config says, across kinds and below the tmpfs of /tmp and /etc"):
      assert in_sandbox("cat /tmp/agent-sandbox-test/t") == "tmp"
      assert in_sandbox("cat /etc/agent-sandbox-test.d/token") == "token"
      # Links at the last name of a source are mounted as links, resolved where the sandbox reads them: there the
      # host's files they name aren't.
      assert in_sandbox("readlink /srv/linked") == "/srv/fixture/linked\n"
      assert in_sandbox("readlink /srv/inner") == "/home/alice/victim-a\n"
      workstation.fail(sandbox_cmd("test -e /srv/linked/f"), sandbox_cmd("test -e /srv/inner"))
      in_sandbox("touch /srv/ro/rw/rw-probe")
      workstation.succeed("test -e /srv/fixture/rw/rw-probe")
      status, out = workstation.execute(sandbox_cmd("touch /srv/ro/probe") + " 2>&1")
      assert status != 0 and "Read-only file system" in out, f"{status} {out}"

  with subtest("/sys a sysfs of the sandbox's own below its cgroup, /tmp a tmpfs below the scratchpad, both of the mount list"):
      tops = top_mounts(in_sandbox)
      sysfs = tops["/sys"]
      assert sysfs["type"] == "sysfs" and {"ro", "nosuid", "nodev", "noexec"} <= set(sysfs["opts"]), sysfs
      cg = tops["/sys/fs/cgroup"]
      assert cg["type"] == "cgroup2" and cg["parent"] == sysfs["id"], cg
      tmp = tops["/tmp"]
      assert tmp["type"] == "tmpfs" and "rw" in tmp["opts"] and tops["/tmp/claude-1000"]["parent"] == tmp["id"], tmp
      # Of the network devices only the sandbox's own: none of the host's sbx- peers.
      names = sorted(in_sandbox("ls /sys/class/net").split())
      links = sorted(l.split(": ")[1].split("@")[0] for l in in_sandbox("ip -o link show").splitlines())
      assert names == links and not [n for n in names if n.startswith("sbx-")], f"{names}, ip link {links}"
      assert in_sandbox("cat /sys/devices/system/cpu/online").strip()
      workstation.fail("dmesg | grep -q 'Mount too revealing'")

  with subtest("subordinate ids"):
      info = bwrap_info()
      # The auto range of alice, 65536 ids, with her own uid and gid mapped to themselves.
      for kind, own in [("uid", 1000), ("gid", 100)]:
          start = int(workstation.succeed(f"grep ^alice: /etc/sub{kind}").split(":")[1])
          got = workstation.succeed(f"grep . /proc/{info['child-pid']}/{kind}_map").split()
          want = [str(n) for n in [0, start, own, own, own, 1, own + 1, start + own + 1, 65535 - own]]
          assert got == want, f"{kind}_map {got}, want {want}"
      got = in_sandbox("grep . /proc/self/uid_map").split()
      assert got == ["0", "0", "1000", "1000", "1000", "1", "1001", "1001", "64535"], got
      assert in_sandbox("id -u").strip() == "1000"
      got = in_sandbox("cat /etc/subuid /etc/subgid")
      assert got == "alice:0:1000\nalice:1001:64535\nalice:0:100\nalice:101:65435\n", repr(got)
      # The second maps as podman does for the root of a container.
      got = in_sandbox("unshare --user --map-auto grep . /proc/self/uid_map").split()
      assert got == ["0", "0", "1000"], got
      out = in_sandbox("unshare --user --map-root-user --map-users=1:1001:10 grep . /proc/self/uid_map")
      assert out.split() == ["0", "1000", "1", "1", "1001", "10"], out
      # Tools that run newuidmap by path get the shim too.
      shim = in_sandbox("readlink -f /usr/bin/newuidmap").strip()
      assert shim.endswith("/bin/subid-broker"), shim
      in_sandbox("touch /tmp/claude-1000/owner")
      assert workstation.succeed(f"stat -c %U:%G {scratchpad}/owner").strip() == "alice:users"
      status, out = workstation.execute(sandbox_cmd("ip link add probe0 type dummy") + " 2>&1")
      assert status != 0 and "Operation not permitted" in out, f"{status} {out}"
      sock = workstation.succeed("ls /run/user/1000/agent-sandbox/subid-broker-*.sock").strip()
      # execute waits for whatever holds its pipe, so the sleep writes elsewhere and gets killed.
      status, out = as_user("alice", "sh -c " + shlex.quote(
          f"unshare --user sleep 30 >/dev/null 2>&1 & sleep 1; SUBID_BROKER_SOCKET={sock}"
          f" {shim.removesuffix('subid-broker')}newuidmap $! 0 1000 1; s=$?; kill $!; exit $s"
      ))
      assert status != 0 and "Client isn't in a sandbox" in out, f"{status} {out}"
      broker = workstation.succeed("pgrep -u alice subid-broker").split()[0]
      assert workstation.succeed(f"cat /proc/{broker}/cgroup").strip().endswith(
          "/claude\\x2ddesktop.slice/claude-desktop-subid.service"), broker
      assert "claude-desktop-app.service" in workstation.succeed(
          "systemctl --user -M alice@ show -P BindsTo claude-desktop-subid"), "subid-broker isn't bound to the app"

  gc_dir = "${stateDir}/nix/var/claude-desktop"
  with subtest("the sandbox's systemd --user: the app its scope, its timers, and the store GC its path unit starts"):
      assert in_sandbox("systemctl --user is-system-running").strip() == "running"
      assert in_sandbox("cat /sys/fs/cgroup/user/init.scope/cgroup.procs").strip()
      assert "100" in in_sandbox("cat /sys/fs/cgroup/user/app.slice/claude-desktop.scope/cgroup.procs").split()
      assert in_sandbox("systemctl --user is-active claude-desktop.scope").strip() == "active"
      timers = in_sandbox("systemctl --user list-timers --all --no-legend")
      assert "claude-desktop-store-gc.timer" in timers, timers
      # The launch moved the GC root, so the path unit collects at once.
      workstation.wait_until_succeeds(f"test ! -e {gc_dir}/gc-pending", timeout=120)
      assert "nix-store --gc" in in_sandbox("journalctl --no-pager -o cat -t claude-desktop-store-gc")
      # On the host it would collect the store of the host.
      gc = in_sandbox("readlink -f /run/current-system/sw/bin/claude-desktop-store-gc").strip()
      status, out = as_user("alice", gc)
      assert status != 0 and "Only runs inside the claude-desktop sandbox" in out, f"{status} {out}"

  keyfile = "${sandboxHome}/.config/glib-2.0/settings/keyfile"
  with subtest("GTK theme follows the portal's color scheme"):
      workstation.succeed(f"grep -qx \"gtk-theme='Adwaita-dark'\" {keyfile}")
      # The watcher writes while the sandbox runs, so the sandbox can plant a link in between.
      in_sandbox("ln -sfn /home/alice/victim-c /home/alice/.config/glib-2.0/settings/keyfile")
      as_alice(
          "${gdbus} call --session --dest org.freedesktop.portal.Desktop"
          " --object-path /org/freedesktop/portal/desktop --method org.freedesktop.portal.Settings.SetColorScheme 0"
      )
      workstation.wait_until_succeeds(f"grep -qx \"gtk-theme='Adwaita'\" {keyfile}", timeout=30)
      workstation.succeed(f"test ! -L {keyfile}")
      assert "secret" not in workstation.succeed(f"cat {keyfile}")
      victims_untouched()

  with subtest("claude:// re-entry joins the running sandbox"):
      reentry = in_sandbox("readlink /proc/self/ns/net /proc/self/ns/pid").split()
      assert reentry == [app_netns, app_pidns], f"re-entry in {reentry}, app in {[app_netns, app_pidns]}"
      assert len(workstation.succeed("cat ${sandboxHome}/stub-app.log").splitlines()) == 1

  with subtest("Chromium sees COSMIC ahead of GNOME, and KDE as is"):
      for host, want in [("ubuntu:GNOME", "ubuntu:COSMIC:GNOME"), ("KDE", "KDE")]:
          got = workstation.succeed(
              f"systemd-run --user -M alice@ --wait --pipe --quiet -E XDG_CURRENT_DESKTOP={host}"
              " -- /etc/profiles/per-user/alice/bin/claude-desktop --exec printenv XDG_CURRENT_DESKTOP"
          ).strip()
          assert got == want, f"{host}: {got!r}, want {want!r}"

  with subtest("The notify socket lies in the sandbox's runtime dir"):
      got = in_sandbox("printenv AGENT_SANDBOX_NOTIFY").strip()
      want = in_sandbox("printenv XDG_RUNTIME_DIR").strip() + "/agent-sandbox-notify.sock"
      assert got == want, f"{got!r}, want {want!r}"

  with subtest("--shell joins the app's namespaces"):
      out = sandbox_shell("readlink /proc/self/ns/net /proc/self/ns/mnt")
      assert out.split() == [app_netns, app_mntns], f"shell in {out.split()}, app in {[app_netns, app_mntns]}"
      out = sandbox_shell("grep NoNewPrivs /proc/self/status")
      assert out.split() == ["NoNewPrivs:", "1"], out
      assert in_sandbox("grep NoNewPrivs /proc/self/status").split() == ["NoNewPrivs:", "1"]

  with subtest("--shell keeps the terminal's TERM, unless its TERMINFO isn't in the sandbox"):
      for env, want in [
          ("TERM=xterm-ghostty TERMINFO=/nonexistent COLORTERM=truecolor", "xterm-256color - truecolor"),
          ("TERM=xterm-ghostty TERMINFO=/etc", "xterm-ghostty /etc"),
          ("TERM=konsole-256color", "konsole-256color -"),
      ]:
          # No ''${...}: systemd-run would expand it.
          out = sandbox_shell('[ -v TERMINFO ] && t=$TERMINFO || t=-; echo "$TERM $t $COLORTERM"', env).strip()
          assert out == want, f"{env}: {out!r}, want {want!r}"

  with subtest("--shell on a terminal: the shell can't type into it for whoever reads it next (TIOCSTI)"):
      # The kernel refuses TIOCSTI without CAP_SYS_ADMIN unless dev.tty.legacy_tiocsti is on (CVE-2017-5226 in bwrap).
      # The control: with it on, the same call succeeds, so nothing else stands in the way.
      def tiocsti():
          push = "import fcntl, termios; fcntl.ioctl(0, termios.TIOCSTI, b'x')"
          out = as_alice("/run/current-system/sw/bin/sh -c " + shlex.quote(
              # exit: a shell that reads its terminal raw never sees the end of the input of script.
              f"echo {shlex.quote(f'python3 -c {shlex.quote(push)} 2>/dev/null; echo pushed=$?; exit')}"
              " | timeout 60 /run/current-system/sw/bin/script -qec"
              " '/etc/profiles/per-user/alice/bin/claude-desktop --shell' /dev/null"
          ))
          assert "pushed=" in out.replace("pushed=$?", ""), f"the shell didn't run on the terminal: {out!r}"
          return "pushed=0" in out
      assert workstation.succeed("cat /proc/sys/dev/tty/legacy_tiocsti").strip() == "0"
      assert not tiocsti(), "the sandbox's shell pushed input into the caller's terminal"
      workstation.succeed("sysctl -q -w dev.tty.legacy_tiocsti=1")
      assert tiocsti(), "TIOCSTI failed with dev.tty.legacy_tiocsti on: the control tells nothing"
      workstation.succeed("sysctl -q -w dev.tty.legacy_tiocsti=0")

  with subtest("the host's runtime dir stays out of the sandbox: the launcher's files, the broker's sockets, nixpak's instance info"):
      # The launcher hands itself files there, and the launcher and the broker take the identity of the sandbox from
      # there (S14).
      workstation.succeed("test -d /run/user/1000/agent-sandbox -a -d /run/user/1000/.flatpak -a -S /run/user/1000/bus")
      inside = in_sandbox("ls -A /run/user/1000").split()
      assert "nixpak-bus" in inside and not {"agent-sandbox", ".flatpak", "bus"} & set(inside), inside
      owner = workstation.succeed("stat -c '%a %U' /run/user/1000/agent-sandbox").strip()
      assert owner == "700 alice", owner
      left = workstation.succeed("ls /run/user/1000/agent-sandbox").split()
      assert not [f for f in left if f.endswith((".vars", ".error", ".activate"))], left

  with subtest("nothing in the sandbox holds a capability once the app runs: not the script that set its pid either"):
      # app-pid.sh execs into app-run.sh without CAP_CHECKPOINT_RESTORE (L4).
      held = in_sandbox("sh -c " + shlex.quote(
          "grep -HE '^Cap(Inh|Prm|Eff|Amb):' /proc/[0-9]*/status | grep -v ':[[:space:]]*0*$' || true"
      ))
      assert held.strip() == "", f"capabilities in the sandbox: {held}"
      scripts = in_sandbox("sh -c " + shlex.quote("cat /proc/[0-9]*/cmdline | tr '\\0' ' '"))
      assert "claude-desktop-app-run" in scripts and "claude-desktop-app-pid" not in scripts, scripts
      assert "systemd --user" in scripts, scripts

  with subtest("re-entries find the app past a process at its pid in a pid ns of the sandbox's own"):
      # A process at the pid of the app in a nested pid ns. With the unshare gone, it hangs off the init of the FHS
      # env, nearer to pid 1 than the app. A child sets ns_last_pid: the shell of unshare is still in the pid ns of the
      # FHS env.
      nest = ("unshare -Urpm sh -c 'sleep infinity & mount -t proc proc /proc;"
              " sh -c \"echo 99 >/proc/sys/kernel/ns_last_pid\"; sleep infinity &'; exec sleep infinity")
      # The init of the nested pid ns, a sleep, ignores SIGTERM, which would hold the stop for its 90 s timeout.
      workstation.succeed(
          "systemd-run --user -M alice@ --unit nest -p KillSignal=SIGKILL"
          " -- /etc/profiles/per-user/alice/bin/claude-desktop --exec sh -c "
          + shlex.quote(nest)
      )
      workstation.wait_until_succeeds(
          "grep -lP '^NSpid:\\t\\d+\\t\\d+\\t\\d+\\t100$' /proc/[0-9]*/status", timeout=30
      )
      assert in_sandbox("readlink /proc/self/ns/pid").strip() == app_pidns, "claude:// joined the nested pid ns"
      out = sandbox_shell("readlink /proc/self/ns/pid /proc/self/ns/mnt").split()
      assert out == [app_pidns, app_mntns], f"--shell in {out}, app in {[app_pidns, app_mntns]}"
      workstation.succeed("systemctl --user -M alice@ stop nest")

  import ipaddress, struct, time
  sandbox_pid = bwrap_info()["child-pid"]
  ns = f"nsenter -t {sandbox_pid} -n"
  # sbx-, uid 1000 in base 36, and a hash of the name claude-desktop.
  primary = "sbx-rs-0470e756"
  pins = "/run/sandbox-uplink/1000-claude-desktop"

  def key(a):
      b = ipaddress.ip_address(a)
      b = ipaddress.IPv6Address(f"::ffff:{a}") if b.version == 4 else b
      return "hex " + " ".join(f"{x:02x}" for x in b.packed)

  def reaches(host, port, run=sandbox_cmd):
      return workstation.execute(run(tcp_connect(host, port)))[0] == 0

  # Those of the hosts that take a connection, all tried at once: a dropped SYN costs each its whole timeout.
  def reached(hosts, port):
      probe = ("import socket, sys, threading\n"
               "def connect(host):\n"
               " try: socket.create_connection((host, int(sys.argv[1])), 3).close(); print(host, flush=True)\n"
               " except OSError: pass\n"
               "threads = [threading.Thread(target=connect, args=(h,)) for h in sys.argv[2:]]\n"
               "[t.start() for t in threads]; [t.join() for t in threads]")
      return set(in_sandbox(f"python3 -c {shlex.quote(probe)} {port} {' '.join(hosts)}").split())

  # count() reads the capture so far, and a call stops it first.
  class capture:
      def __init__(self, dev, filt, netns=""):
          self.unit = f"cap-{dev}"
          workstation.succeed(f"systemd-run --collect --unit={self.unit} -p StandardError=truncate:/tmp/{self.unit}.err"
                              f" {netns} /run/current-system/sw/bin/tcpdump --immediate-mode -U -ni {dev}"
                              f" -w /tmp/{self.unit}.pcap {shlex.quote(filt)}")
          workstation.wait_until_succeeds(f"grep -q 'listening on' /tmp/{self.unit}.err", timeout=30)
          self.running = True

      def count(self, read=""):
          if self.running:
              time.sleep(1)
          read = f" {shlex.quote(read)}" if read else ""
          return int(workstation.succeed(f"tcpdump -nr /tmp/{self.unit}.pcap{read} 2>/dev/null | wc -l").strip())

      def __call__(self, read=""):
          if self.running:
              time.sleep(1)
              workstation.succeed(f"systemctl stop {self.unit}")
              self.running = False
          return self.count(read)

  with subtest("the netkit pair: eth0 with the sandbox's addresses and routes, its programs and maps pinned, registered"):
      workstation.succeed(sandbox_cmd("grep -qx 'nameserver ${routerIP}' /etc/resolv.conf"))
      links = in_sandbox("ip -o link show")
      # mesh-1000 comes from the start hooks.
      assert [l.split(":")[1].strip().split("@")[0] for l in links.splitlines()] == ["lo", "eth0", "mesh-1000"], links
      assert "netkit" in in_sandbox("ip -d link show eth0")
      sb4 = in_sandbox("ip -4 -o addr show dev eth0").split()[3]
      sb6 = in_sandbox("ip -6 -o addr show dev eth0 scope global").split()[3]
      assert ipaddress.ip_interface(sb4) in ipaddress.ip_network("169.254.100.0/22") and sb4.endswith("/32"), sb4
      assert sb6.startswith("fd") and sb6.endswith("/128"), sb6
      sb4, sb6 = sb4.split("/")[0], sb6.split("/")[0]
      assert "default dev eth0" in in_sandbox("ip -4 route") and "default dev eth0" in in_sandbox("ip -6 route")
      assert "netkit" in workstation.succeed(f"ip -d link show {primary}")
      for a in [sb4, sb6]:
          assert f"dev {primary}" in workstation.succeed(f"ip route get {a}")
      assert workstation.succeed(f"cat /proc/sys/net/ipv{{4,6}}/conf/{primary}/forwarding").split() == ["1", "1"]
      print(workstation.succeed(f"bpftool net show dev {primary}", "bpftool link show"))
      assert sorted(workstation.succeed(f"ls {pins}").split()) == ["flows", "peer", "ports", "primary", "sandbox"]
      assert workstation.succeed(f"stat -c '%a %U %G' {pins}").strip() == "770 alice sandbox-uplink"
      assert workstation.succeed("stat -c '%a %U %G' /run/sandbox-uplink").strip() == "1770 sandbox-uplink sandbox-uplink"
      for a in [sb4, sb6]:
          workstation.succeed(f"bpftool map lookup pinned /run/sandbox-uplink/sandboxes key {key(a)}")
      assert as_user("alice", f"ls {pins}")[0] != 0

  hooks = "/run/wrappers/bin/sandbox-hooks"
  hook_gid = workstation.succeed("getent group sandbox-hooks | cut -d: -f3").strip()

  def hook_status(path):
      got = workstation.succeed(f"cat {path}").splitlines()
      return got, {l.split(":")[0]: l.split()[1:] for l in got if ":" in l}

  with subtest("hooks: the wrapper holds the union of the hooks' capabilities, setgid sandbox-hooks"):
      assert workstation.succeed(f"getcap $(readlink -f {hooks})").strip().endswith("cap_net_admin=ep"), \
          workstation.succeed(f"getcap $(readlink -f {hooks})")
      assert workstation.succeed(f"stat -c '%a %U %G' {hooks}").strip() == "2511 root sandbox-hooks"

  with subtest("hooks: the start hooks ran with their own capabilities alone, the launcher's routed mesh-1000"):
      dev = in_sandbox("ip -o addr show dev mesh-1000")
      assert "inet 10.98.0.1/32" in dev, dev
      assert "10.98.0.0/16 dev mesh-1000" in in_sandbox("ip -4 route"), in_sandbox("ip -4 route")
      assert ",UP" in in_sandbox("ip -o link show dev mesh-1000")
      for path, caps in [("/tmp/hook-start-1000-claude-desktop", "0000000000001000"), ("/tmp/hook-nocaps-1000-claude-desktop", "0000000000000000")]:
          got, fields = hook_status(path)
          for cap in ["CapInh", "CapPrm", "CapEff", "CapAmb"]:
              assert fields[cap] == [caps], f"{path} {cap}: {got}"
          # The real gid too: bash drops an effective gid that differs from the real one.
          assert fields["Gid"] == [hook_gid] * 4, got
          assert "args=start 1000 claude-desktop" in got and "pwd=/" in got and not [l for l in got if l.startswith("env=")], got
      status, out = workstation.execute(sandbox_cmd("ip link set mesh-1000 down") + " 2>&1")
      assert status != 0 and "Operation not permitted" in out, out

  with subtest("hooks: alice can't look into her own hook, which holds CAP_NET_ADMIN of the host"):
      hook_ns = spawn("alice-hook-ns", "alice", "/run/current-system/sw/bin/unshare -Urn")
      workstation.succeed("touch /tmp/hook-hold")
      workstation.succeed(f"systemd-run --unit hook-start -p User=alice -- {hooks} start --name=hooktest {hook_ns}")
      workstation.wait_until_succeeds("test -s /tmp/hook-pid", timeout=30)
      hook = workstation.succeed("cat /tmp/hook-pid").strip()
      for path in [f"/proc/{hook}/environ", f"/proc/{hook}/mem"]:
          status, out = as_user("alice", f"cat {path}")
          assert status != 0 and "Permission denied" in out, f"{path}: {status} {out}"
      status, out = as_user("alice", f"readlink /proc/{hook}/fd/3")
      assert status != 0, f"fd 3 of the hook: {out}"
      workstation.succeed("rm /tmp/hook-hold /tmp/hook-pid")
      workstation.wait_until_fails("systemctl is-active hook-start", timeout=30)
      assert workstation.succeed("systemctl show -P ExecMainStatus hook-start").strip() == "0"
      workstation.succeed(f"nsenter -t {hook_ns} -n ip link show mesh-1000")

  with subtest("hooks: sandbox-hooks checks what it's given before any hook runs"):
      workstation.succeed("rm -f /tmp/hook-*hooktest*")
      bob_ns = spawn("bob-hook-ns", "bob", "/run/current-system/sw/bin/unshare -Urn")
      for args, error in [(f"start --name=claude-desktop {bob_ns}", "belongs to uid 1001, not 1000"),
                          (f"start --name=Work {hook_ns}", "is not [a-z][a-z0-9-]*"),
                          ("start --name=claude-desktop $$", "shares the caller's network namespace")]:
          status, out = as_user("alice", f"sh -c {shlex.quote(f'exec {hooks} {args}')}")
          assert status == 1 and error in out, f"{args}: {status} {out}"
      status, out = as_user("nobody", f"{hooks} stop --name=claude-desktop")
      assert status == 1 and "Only members of group users may run sandbox-hooks" in out, out
      cfg = "/etc/agent-sandbox/hooks.json"
      orig = workstation.succeed(f"readlink {cfg}").strip()
      hook = workstation.succeed(f"${pkgs.jq}/bin/jq -r '.start[0].path' {cfg}").strip()
      workstation.succeed(f"cp {cfg} /tmp/hooks-alice.json && chown alice /tmp/hooks-alice.json",
                          f"cp {hook} /tmp/hook-alice && chown alice /tmp/hook-alice",
                          "echo '{\"start\": [{\"path\": \"/tmp/hook-alice\"}]}' >/tmp/hooks-hook.json")
      for conf, error in [("/tmp/hooks-alice.json", f"{cfg} is not root owned: it belongs to uid 1000"),
                          ("/tmp/hooks-hook.json", "/tmp/hook-alice is not root owned: it belongs to uid 1000")]:
          workstation.succeed(f"ln -sfn {conf} {cfg}")
          status, out = as_user("alice", f"{hooks} start --name=hooktest {hook_ns}")
          assert status == 1 and error in out, f"{conf}: {status} {out}"
      workstation.succeed(f"ln -sfn {orig} {cfg}", "systemctl stop alice-hook-ns bob-hook-ns")
      workstation.fail("ls /tmp/hook-*hooktest*")

  with subtest("DNS from the host's resolved: the uplink's server alone, followed in place"):
      conf = "${sandboxHome}/.config/resolv.conf"
      want = "nameserver ${routerIP}\nsearch lan.test\n"
      assert workstation.succeed(f"cat {conf}") == want, workstation.succeed(f"cat {conf}")
      assert in_sandbox("python3 -c 'import socket; print(socket.gethostbyname(\"github.com\"))'").strip() == "${routerIP}"
      inode = workstation.succeed(f"stat -c %i {conf}")
      workstation.succeed("resolvectl dns eth1 ${routerIP6}")
      workstation.wait_until_succeeds(f"grep -qx 'nameserver ${routerIP6}' {conf}", timeout=10)
      assert workstation.succeed(f"cat {conf}") == "nameserver ${routerIP6}\nsearch lan.test\n"
      assert workstation.succeed(f"stat -c %i {conf}") == inode, "resolv.conf replaced, not written in place"
      workstation.succeed(sandbox_cmd("grep -qx 'nameserver ${routerIP6}' /etc/resolv.conf"))
      workstation.succeed("resolvectl dns eth1 ${routerIP} 127.0.0.1")
      workstation.wait_until_succeeds(f"grep -qx 'nameserver ${routerIP}' {conf}", timeout=10)
      assert workstation.succeed(f"cat {conf}") == want

  with subtest("split DNS stays out: the uplink no default route of resolved leaves no server"):
      # DefaultRoute emits no PropertiesChanged (EmitsChangedSignal("false"), as Manager.Domains does), so the DNS
      # of the link changes with it to make the launcher read again.
      workstation.succeed("resolvectl default-route eth1 no")
      workstation.succeed("resolvectl dns eth1 ${routerIP6}")
      workstation.wait_until_succeeds(f"test ! -s {conf}", timeout=10)
      workstation.fail(sandbox_cmd("test -s /etc/resolv.conf"))
      workstation.succeed("resolvectl default-route eth1 yes")
      workstation.succeed("resolvectl dns eth1 ${routerIP} 127.0.0.1")
      workstation.wait_until_succeeds(f"grep -qx 'nameserver ${routerIP}' {conf}", timeout=10)
      assert workstation.succeed(f"cat {conf}") == want

  with subtest("the sandbox reaches the LAN and the internet stand-in, IPv4 and IPv6, and nothing of the host's"):
      outside = {"${routerIP}", "${routerIP6}", "${internet4}", "${internet6}"}
      assert reached(outside, 443) == outside
      workstation.succeed(
          "ip link add br0 type bridge && ip addr add 10.98.0.1/24 dev br0 && ip link set br0 up",
          "ip netns add ctr && ip link add vb0 type veth peer vb1 && ip link set vb0 master br0 && ip link set vb0 up",
          "ip link set vb1 netns ctr && ip netns exec ctr ip addr add 10.98.0.2/24 dev vb1",
          "ip netns exec ctr ip link set vb1 up && ip netns exec ctr ip link set lo up",
          "ip netns exec ctr ip route add default via 10.98.0.1",
          "systemd-run --unit ctr-web ip netns exec ctr ${pkgs.python3}/bin/python3 -m http.server 80 --directory /var/empty",
      )
      workstation.wait_until_succeeds("curl -sf -m3 http://10.98.0.2/", timeout=30)
      stop = capture("br0", f"host {sb4}")
      # What the peer program passes into the host stack shows on the primary.
      stop_local = capture(primary, f"src host {sb4} or src host {sb6}")
      assert not reached(["${workstationIP}", "10.99.0.1", "10.98.0.2", "10.98.0.1"], 80)
      assert stop() == 0, "the sandbox reached the bridge"
      # kube-proxy turns route_localnet on.
      workstation.succeed(
          f"sysctl -w net.ipv4.conf.all.route_localnet=1 net.ipv4.conf.{primary}.route_localnet=1",
          f"{ns} ip route del table local local 127.0.0.1 dev lo",
          f"{ns} ip route del table local local 127.0.0.0/8 dev lo",
          f"{ns} sysctl -w net.ipv4.conf.all.route_localnet=1 net.ipv4.conf.eth0.route_localnet=1",
          f"{ns} ip route add 127.0.0.1/32 dev eth0 src {sb4}",
      )
      workstation.fail(f"{ns} curl -sf -m3 http://127.0.0.1:80/")
      # The positive control: a reply on a flow of a granted port, the one thing the peer program passes into the host
      # stack.
      srv = ("import socket; s = socket.create_server(('::', 8090), family=socket.AF_INET6, dualstack_ipv6=True);"
             " c = s.accept()[0]; c.recv(1024); c.sendall(b'HTTP/1.0 200 OK\\r\\n\\r\\n'); c.close()")
      in_sandbox(f"sh -c {shlex.quote(f'setsid python3 -c {shlex.quote(srv)} >/dev/null 2>&1 </dev/null &')}")
      workstation.wait_until_succeeds(f"{ns} ss -Hltn 'sport = :8090' | grep -q .", timeout=30)
      status, out = as_user("alice", f"{netkit} grant --name=claude-desktop tcp 8090")
      assert status == 0, out
      status, out = as_user("alice", f"curl -sf -m3 -o /dev/null http://{sb4}:8090/")
      assert status == 0, out
      status, out = as_user("alice", f"{netkit} revoke --name=claude-desktop tcp 8090")
      assert status == 0, out
      assert stop_local("src port 8090") > 0, "no reply of the sandbox on the primary"
      assert stop_local("not src port 8090") == 0, "the sandbox reached the host stack"
      workstation.succeed(
          f"{ns} ip route del 127.0.0.1/32 dev eth0",
          # lo coming up puts its local routes back.
          f"{ns} ip link set lo down",
          f"{ns} ip link set lo up",
          f"{ns} sysctl -w net.ipv4.conf.all.route_localnet=0 net.ipv4.conf.eth0.route_localnet=0",
          f"sysctl -w net.ipv4.conf.all.route_localnet=0 net.ipv4.conf.{primary}.route_localnet=0",
      )

  with subtest("a source other than the sandbox's own goes nowhere"):
      workstation.succeed(f"{ns} ip addr add 169.254.103.250/32 dev eth0", f"{ns} ip addr add fd00::bad/128 dev eth0 nodad")
      # einat maps a leaked spoofed source to the address of the host like a legitimate one, so only the count tells
      # them apart.
      stop = capture("eth1", "icmp[icmptype] == icmp-echo or (icmp6 and ip6[40] == 128)")
      workstation.succeed(f"{ns} ping -c1 -W2 -I {sb4} ${internet4}", f"{ns} ping -c1 -W2 -I {sb6} ${internet6}")
      legit = stop.count()
      assert stop.count("icmp") > 0 and stop.count("icmp6") > 0, "the sandbox pings didn't leave"
      workstation.fail(f"{ns} ping -c1 -W2 -I 169.254.103.250 ${internet4}")
      workstation.fail(f"{ns} ping -c1 -W2 -I fd00::bad ${internet6}")
      workstation.fail(f"{ns} ping -c1 -W2 -I 169.254.103.250 ${routerIP}")
      workstation.fail(f"{ns} ping -c1 -W2 -I fd00::bad ${routerIP6}")
      assert stop() == legit, "a spoofed packet left"
      workstation.succeed(f"{ns} ip addr del 169.254.103.250/32 dev eth0", f"{ns} ip addr del fd00::bad/128 dev eth0")

  with subtest("the sandbox holds no CAP_NET_RAW or CAP_NET_ADMIN over its netns: no AF_PACKET socket, eth0 left alone"):
      packet = "python3 -c " + shlex.quote("import socket; s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW); s.bind(('eth0', 0)); print('bound')")
      # The positive control: root of the host in the sandbox netns.
      assert workstation.succeed(f"{ns} ${pkgs.python3}/bin/{packet}").strip() == "bound"
      for cmd in [packet, f"unshare --user --map-root-user {packet}", f"unshare --user --map-auto --map-root-user {packet}",
                  "ip link set eth0 down", "unshare --user --map-root-user ip link set eth0 down"]:
          status, out = workstation.execute(sandbox_cmd(cmd) + " 2>&1")
          assert status != 0 and ("Operation not permitted" in out or "PermissionError" in out), f"{cmd}: {status} {out}"
      assert ",UP," in in_sandbox("ip -o link show eth0")

  with subtest("a VLAN device on eth0 gets nothing out"):
      # As root: the sandbox holds no CAP_NET_ADMIN over its netns. netkit offloads the tag to the skb.
      # eth0 has no MAC, and a VLAN device can't come up without one. ARP off, as the peer program drops it.
      workstation.succeed(f"{ns} ip link add link eth0 name eth0.5 address 02:00:00:00:00:05 type vlan id 5",
                          f"{ns} ip link set eth0.5 arp off up",
                          f"{ns} ip route add ${internet4}/32 dev eth0.5 src {sb4}")
      # icmp first: vlan shifts the offsets of what follows it.
      stop = capture("eth1", "icmp or vlan")
      tagged = capture("eth0", "vlan", ns)
      workstation.fail(f"{ns} ping -c1 -W2 ${internet4}")
      assert tagged() > 0, "no tagged frame on eth0"
      assert stop.count() == 0, "a tagged packet left"
      workstation.succeed(f"{ns} ip link del eth0.5", f"{ns} ping -c1 -W2 ${internet4}")
      assert stop() > 0, "the ping without the VLAN device didn't leave"

  with subtest("cloud metadata services on the LAN are out of reach: link-local, and the ULAs, CGNAT and public addresses of clouds"):
      metadata = ["169.254.169.254", "100.100.100.200", "168.63.129.16", "fd00:ec2::254", "fd20:ce::254", "fd00:42::42"]
      routes = [f"{h}/32 via ${routerIP}" if "." in h else f"{h}/128 via ${routerIP6}" for h in metadata]
      workstation.succeed(*[f"ip route add {r}" for r in routes],
                          *[f"curl -sf -m3 -o /dev/null 'http://{h if ':' not in h else '[' + h + ']'}:443/'" for h in metadata])
      # The internet stand-in is the positive control.
      stop = capture("eth1", " or ".join(f"host {h}" for h in metadata + ["${internet4}", "${internet6}"]))
      assert reached(metadata + ["${internet4}", "${internet6}"], 443) == {"${internet4}", "${internet6}"}
      assert stop.count("host ${internet4}") > 0 and stop.count("host ${internet6}") > 0, "the sandbox didn't reach the internet"
      for host in metadata:
          assert stop(f"host {host}") == 0, f"the sandbox reached {host}"
      workstation.succeed(*[f"ip route del {r}" for r in routes])

  with subtest("a full-tunnel VPN: the sandbox leaves through the uplink, nothing of it into the VPN's device"):
      workstation.succeed("ip link add vpn0 type dummy && ip link set vpn0 up")
      shapes = {
          # wg-quick: a table of its own, the default of main suppressed.
          "wg-quick": [f"ip {f} {c}" for f in ["-4", "-6"] for c in [
              "route add default dev vpn0 table 51820", "rule add not fwmark 51820 table 51820",
              "rule add table main suppress_prefixlength 0"]],
          # NetworkManager, OpenVPN: two halves of the address space in main.
          "split": ["ip route add 0.0.0.0/1 dev vpn0", "ip route add 128.0.0.0/1 dev vpn0",
                    "ip -6 route add ::/1 dev vpn0", "ip -6 route add 8000::/1 dev vpn0"],
      }
      undo = {
          "wg-quick": [f"ip {f} {c}" for f in ["-4", "-6"] for c in [
              "rule del not fwmark 51820 table 51820", "rule del table main suppress_prefixlength 0",
              "route flush table 51820"]],
          "split": ["ip route del 0.0.0.0/1", "ip route del 128.0.0.0/1", "ip -6 route del ::/1", "ip -6 route del 8000::/1"],
      }
      for shape, cmds in shapes.items():
          workstation.succeed(*cmds)
          for host in ["${internet4}", "${internet6}"]:
              assert "dev vpn0" in workstation.succeed(f"ip route get {host}"), f"{shape}: {host}"
          stop = capture("vpn0", f"host {sb4} or host {sb6}")
          for host in ["${internet4}", "${internet6}"]:
              assert reaches(host, 443), f"{shape}: {host}"
          assert stop() == 0, f"{shape}: the sandbox went into the VPN"
          workstation.succeed(*undo[shape])
      workstation.succeed("ip link del vpn0")

  with subtest("another NIC, an einat uplink without the default route: its subnets out of reach, though the host reaches them"):
      # eth0 is the QEMU user network, its router at 10.0.2.2, without a global IPv6 address.
      other = ["10.0.2.2"]
      for a in other:
          assert "dev eth0" in workstation.succeed(f"ip route get {a}"), a
          workstation.execute(f"ping -c1 -W2 {a}")
          assert "lladdr" in workstation.succeed(f"ip neigh show {a} dev eth0"), f"the host doesn't reach {a}"
      stop = capture("eth0", "tcp port 80")
      for a in other:
          assert not reaches(a, 80), a
          # The positive control: a SYN of the host itself, from a port einat doesn't map to (61000-63999).
          workstation.execute(f"curl -s -m3 --local-port 40080 -o /dev/null http://{a}:80/")
      assert stop("port 40080") > 0, "the SYN of the host didn't leave eth0"
      assert stop("not port 40080") == 0, "the sandbox reached the subnet of eth0"

  with subtest("on-link addresses without a neighbour entry: a burst to random ones leaves the host neighbour table bounded"):
      a6 = json.loads(workstation.succeed("ip -j -6 addr show dev eth1 scope global"))[0]["addr_info"][0]
      net = ipaddress.ip_interface(f"{a6['local']}/{a6['prefixlen']}").network
      neighbours = lambda: len(workstation.succeed("ip -6 neigh show dev eth1").splitlines())
      before = neighbours()
      burst = ("import os, socket, ipaddress; n = ipaddress.ip_network('{net}'); s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)\n"
               "for _ in range(1000): s.sendto(b'x', (str(n[int.from_bytes(os.urandom(8), 'big')]), 9))")
      in_sandbox(f"python3 -c {shlex.quote(burst.format(net=net))}")
      after = neighbours()
      print(f"neighbours on eth1: {before}, after 1000 random addresses {after}")
      # NEIGH_BURST (64) and NEIGH_RATE (16 a second) while it sends.
      assert before < after <= before + 100, (before, after)
      workstation.succeed("ping -c1 -W2 ${routerIP}", "ping -6 -c1 -W2 ${routerIP6}")
      assert reaches("${internet6}", 443) and reaches("${routerIP6}", 443)

  with subtest("IPv6 in the sandbox only while the host has an IPv6 default route: without, a dual-stack name over IPv4 at once"):
      # Taking eth0 down drops the default route of its router advertisements, which dhcpcd would put back.
      workstation.succeed("ip link set eth0 down", "ip -6 route del default via ${routerIP6} dev eth1")
      assert workstation.succeed("ip -6 route show default").strip() == ""
      workstation.wait_until_succeeds(f"out=$({sandbox_cmd('ip -6 route show default')}) && test -z \"$out\"", timeout=10)
      assert "default dev eth0" in in_sandbox("ip -4 route show default")
      timed = ("import socket, sys, time; t = time.monotonic()\n"
               "try: socket.create_connection((sys.argv[1], 443), 10).close(); r = 'connected'\n"
               "except OSError as e: r = type(e).__name__\n"
               "print(r, time.monotonic() - t)")
      run = lambda host: in_sandbox(f"python3 -c {shlex.quote(timed)} {host}").split()
      # dual.test has A and AAAA records.
      result, took = run("${internet6}")
      assert result != "connected" and float(took) < 2, (result, took)
      result, took = run("dual.test")
      assert result == "connected" and float(took) < 2, (result, took)
      workstation.succeed("ip -6 route add default via ${routerIP6} dev eth1 metric 1", "ip link set eth0 up")
      workstation.wait_until_succeeds(sandbox_cmd("ip -6 route show default") + " | grep -q 'default dev eth0'", timeout=10)
      assert reaches("${internet6}", 443)

  with subtest("port forwarding: a granted port from the processes of alice on the host alone, its flows gone with the grant"):
      in_sandbox("sh -c 'setsid python3 -m http.server 8080 --bind :: >/dev/null 2>&1 </dev/null &'")
      workstation.wait_until_succeeds(sandbox_cmd(tcp_connect("::1", 8080)), timeout=30)
      curl = lambda user, a: as_user(user, f"curl -gsf -m3 -o /dev/null http://{a}:8080/")[0] == 0
      assert not curl("alice", sb4)
      status, out = as_user("alice", f"{netkit} grant --name=claude-desktop tcp 8080")
      assert status == 0, out
      assert curl("alice", sb4) and curl("alice", f"[{sb6}]")
      flows = lambda: json.loads(workstation.succeed(f"bpftool -j map dump pinned {pins}/flows"))
      assert flows(), "no flow recorded"
      for user in ["bob", "root"]:
          assert not curl(user, sb4) and not curl(user, f"[{sb6}]"), user
      # A packet the host forwards has no socket, so the primary program drops it, granted port or not.
      workstation.succeed("sysctl -w net.ipv4.conf.br0.forwarding=1")
      stop = capture("eth0", "host 10.98.0.2", ns)
      routed = capture(primary, "src host 10.98.0.2 and tcp[tcpflags] & tcp-syn != 0")
      workstation.fail(f"ip netns exec ctr curl -sf -m3 http://{sb4}:8080/")
      assert routed() > 0, "the forwarded SYN didn't reach the primary"
      assert stop() == 0, "a forwarded packet reached the sandbox"
      workstation.succeed("sysctl -w net.ipv4.conf.br0.forwarding=0")
      # bob has no sandbox of that name.
      status, out = as_bob(f"{netkit} grant --name=claude-desktop tcp 8080")
      assert status != 0 and "does the sandbox run?" in out, out

  with subtest("port forwarding: a SYN of the sandbox on a flow gets nowhere with its TCP flags outside the linear part"):
      # Keeps the flow alive.
      hold = ("import socket, time; c = socket.create_connection(('{a}', 8080), 3); print(*c.getsockname(), flush=True);"
              " time.sleep(120)")
      workstation.succeed(f"systemd-run --unit=hold-8080 -p User=alice -p StandardOutput=file:/tmp/hold-8080 "
                          f"${pkgs.python3}/bin/python3 -c {shlex.quote(hold.format(a=sb4))}")
      workstation.wait_until_succeeds("test -s /tmp/hold-8080", timeout=10)
      host, host_port = workstation.succeed("cat /tmp/hold-8080").split()
      # A SYN past a page, whose hdr_len puts the ports in the linear part and the flags not (af_packet.c packet_snd),
      # as root in the sandbox netns. Then the positive control, a linear ACK.
      frames = ("import socket, struct, sys\n"
                "src, dst, sport, dport = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])\n"
                "def frame(flags, payload, linear):\n"
                "    tcp = struct.pack('!HHIIBBHHH', sport, dport, 1, 1, 5 << 4, flags, 65535, 0, 0) + payload\n"
                "    ip = struct.pack('!BBHHHBBH4s4s', 0x45, 0, 20 + len(tcp), 0, 0x4000, 64, 6, 0, socket.inet_aton(src), socket.inet_aton(dst))\n"
                "    return struct.pack('=BBHHHH', 0, 0, linear, 0, 0, 0) + bytes(12) + b'\\x08\\x00' + ip + tcp\n"
                "s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)\n"
                "s.setsockopt(263, 15, 1)  # SOL_PACKET, PACKET_VNET_HDR\n"
                "s.bind(('eth0', 0x0800))\n"
                "for f in [frame(0x02, bytes(5000), 14 + 20 + 8), frame(0x10, bytes(), 0)]:\n"
                "    try: s.send(f)\n"
                "    except OSError as e: print(e)  # ENOBUFS: peer dropped it\n")
      mtu = workstation.succeed(f"{ns} cat /sys/class/net/eth0/mtu").strip()
      workstation.succeed(f"{ns} ip link set eth0 mtu 9000")
      passed = capture(primary, f"src host {sb4} and tcp src port 8080 and dst host {host} and tcp dst port {host_port}")
      workstation.succeed(f"{ns} ${pkgs.python3}/bin/python3 -c {shlex.quote(frames)} {sb4} {host} 8080 {host_port}")
      assert passed("tcp[tcpflags] & tcp-ack != 0") > 0, "the ACK of the control didn't reach the host"
      assert passed.count("tcp[tcpflags] & tcp-syn != 0") == 0, "a SYN of the sandbox reached the host"
      workstation.succeed(f"{ns} ip link set eth0 mtu {mtu}", "systemctl stop hold-8080")

  with subtest("port forwarding: a RST of the host ends its flow, a FIN marks it for the short timeout, the revoke all of them"):
      def flow(port):
          for e in flows():
              k, v = (bytes(int(x, 16) for x in e[f]) for f in ["key", "value"])
              if int.from_bytes(k[18:20], "little") == port:
                  return v
      close = ("import socket, struct; c = socket.create_connection(('{a}', 8080), 3); print(c.getsockname()[1]);"
               " {linger}c.close()")
      linger = "c.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0)); "
      py = "${pkgs.python3}/bin/python3"
      rst, fin = (int(as_user("alice", f"{py} -c {shlex.quote(close.format(a=sb4, linger=l))}")[1]) for l in [linger, ""])
      time.sleep(1)
      assert flow(rst) is None, f"the flow outlived the RST: {flows()}"
      assert flow(fin) is not None and flow(fin)[8] == 1, f"the FIN didn't mark the flow: {flows()}"
      status, out = as_user("alice", f"{netkit} revoke --name=claude-desktop tcp 8080")
      assert status == 0, out
      assert not flows(), f"flows left: {flows()}"
      assert not curl("alice", sb4)

  with subtest("port forwarding: a UDP flow idle for 2 minutes carries no reply, only packets of the host renew it, and a port no longer granted none"):
      # Replies at once, 4 and 12 seconds later.
      echo = ("import socket, threading; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(('0.0.0.0', 5300));"
              " [(s.sendto(b'now', a), threading.Timer(4, s.sendto, (b's1', a)).start(), threading.Timer(12, s.sendto, (b's2', a)).start())"
              " for d, a in iter(lambda: s.recvfrom(64), None)]")
      in_sandbox(f"sh -c {shlex.quote(f'setsid python3 -c {shlex.quote(echo)} >/dev/null 2>&1 </dev/null &')}")
      status, out = as_user("alice", f"{netkit} grant --name=claude-desktop udp 5300")
      assert status == 0, out
      # Only the datagrams of a connected socket start a flow.
      ask = ("import socket; c = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); c.settimeout(15); c.bind(('0.0.0.0', {port}));"
             f" c.connect(('{sb4}', 5300)); c.send(b'x')\n"
             "while True:\n"
             " try: print(c.recv(9).decode(), flush=True)\n"
             " except TimeoutError: print('timeout'); break")
      def ask_unit(port):
          workstation.succeed(f"systemd-run --unit=udp-{port} -p User=alice -p StandardOutput=file:/tmp/udp-{port} "
                              f"{py} -c {shlex.quote(ask.format(port=port))}")
          workstation.wait_until_succeeds(f"grep -qx now /tmp/udp-{port}", timeout=10)
      def answers(port):
          workstation.wait_until_fails(f"systemctl is-active udp-{port}", timeout=40)
          return workstation.succeed(f"cat /tmp/udp-{port}").split()
      def last_seen(port, ago):
          flow_key = next(e["key"] for e in flows() if bytes(int(x, 16) for x in e["key"])[18:20] == port.to_bytes(2, "little"))
          now = int(workstation.succeed(f"{py} -c 'import time; print(time.clock_gettime_ns(time.CLOCK_BOOTTIME))'"))
          assert now > 130 * 10**9, now
          value = " ".join(f"{x:02x}" for x in (now - ago * 10**9).to_bytes(8, "little") + bytes(8))
          workstation.succeed(f"bpftool map update pinned {pins}/flows key hex {' '.join(k[2:] for k in flow_key)} value hex {value}")
      # Three flows at once, each with a port and so an entry of its own.
      ask_unit(40001)
      # Last seen 121 seconds ago (CLOCK_BOOTTIME, as bpf_ktime_get_boot_ns), once the first reply passed.
      ask_unit(40002)
      last_seen(40002, 121)
      # 114 seconds ago: s1 passes at 118 and doesn't renew the flow, so s2 at 126 doesn't pass.
      ask_unit(40003)
      last_seen(40003, 114)
      assert answers(40001) == ["now", "s1", "s2", "timeout"], answers(40001)
      assert answers(40002) == ["now", "timeout"], answers(40002)
      assert answers(40003) == ["now", "s1", "timeout"], answers(40003)
      ask_unit(40004)
      port_key = " ".join(f"{x:02x}" for x in struct.pack("=I", 17 << 16 | 5300))
      workstation.succeed(f"bpftool map delete pinned {pins}/ports key hex {port_key}")
      assert answers(40004) == ["now", "timeout"], answers(40004)
      status, out = as_user("alice", f"{netkit} revoke --name=claude-desktop udp 5300")
      assert status == 0, out

  with subtest("port forwarding: a UDP flow outliving its socket: a socket of bob bound to its port after gets nothing"):
      status, out = as_user("alice", f"{netkit} grant --name=claude-desktop udp 5300")
      assert status == 0, out
      sent = capture("eth0", "udp src port 5300", ns)
      passed = capture(primary, "udp src port 5300")
      # alice gets the first reply and closes. The sandbox sends again 4 and 12 seconds later.
      once = ("import socket; c = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); c.settimeout(5); c.bind(('0.0.0.0', 40005));"
              f" c.connect(('{sb4}', 5300)); c.send(b'x'); print(c.recv(9).decode())")
      status, out = as_user("alice", f"{py} -c {shlex.quote(once)}")
      assert status == 0 and out.strip() == "now", out
      listen = ("import socket; u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.settimeout(15); u.bind(('0.0.0.0', 40005))\n"
                "while True:\n"
                " try: print(u.recv(9).decode(), flush=True)\n"
                " except TimeoutError: print('timeout'); break")
      workstation.succeed(f"systemd-run --unit=udp-bob -p User=bob -p StandardOutput=file:/tmp/udp-bob {py} -c {shlex.quote(listen)}")
      workstation.wait_until_fails("systemctl is-active udp-bob", timeout=40)
      assert sent() == 3, "the sandbox didn't send its three replies"
      assert passed() == 1, "a reply after the socket of alice closed reached the host"
      assert workstation.succeed("cat /tmp/udp-bob").split() == ["timeout"], workstation.succeed("cat /tmp/udp-bob")
      status, out = as_user("alice", f"{netkit} revoke --name=claude-desktop udp 5300")
      assert status == 0, out

  with subtest("port forwarding: a sandbox address spoofed from a bridge (rp_filter off) gets no answer of alice in"):
      listen = ("import socket, threading; u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.bind(('0.0.0.0', 5301));"
                " t = socket.create_server(('0.0.0.0', 8081)); threading.Thread(target=lambda: [t.accept() for _ in iter(int, 1)], daemon=True).start();"
                " [u.sendto(b'answer', a) for d, a in iter(lambda: u.recvfrom(64), None)]")
      workstation.succeed(f"systemd-run --unit=alice-listen -p User=alice {py} -c {shlex.quote(listen)}")
      for p in ["udp 5300", "tcp 8080"]:
          status, out = as_user("alice", f"{netkit} grant --name=claude-desktop {p}")
          assert status == 0, out
      rp = workstation.succeed("sysctl -n net.ipv4.conf.all.rp_filter net.ipv4.conf.br0.rp_filter").split()
      workstation.succeed("sysctl -w net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.br0.rp_filter=0",
                          f"ip netns exec ctr ip addr add {sb4}/32 dev vb1")
      workstation.wait_until_succeeds("ss -Hlun 'sport = :5301' | grep -q . && ss -Hltn 'sport = :8081' | grep -q .", timeout=30)
      answered = "udp src port 5301 or tcp src port 8081"
      stop = capture("eth0", answered, ns)
      routed = capture(primary, answered)
      spoof = ("import socket; u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.bind(('{a}', 5300)); u.sendto(b'x', ('10.98.0.1', 5301));"
               " t = socket.socket(); t.bind(('{a}', 8080)); t.settimeout(3)\n"
               "try: t.connect(('10.98.0.1', 8081))\nexcept OSError: pass")
      workstation.succeed(f"ip netns exec ctr {py} -c {shlex.quote(spoof.format(a=sb4))}")
      assert routed("udp") > 0 and routed("tcp") > 0, "the answers didn't reach the primary"
      assert stop() == 0, "an answer to a spoofed sandbox address reached the sandbox"
      assert not [e for e in flows() if bytes(int(x, 16) for x in e["key"])[18:20] in [(5301).to_bytes(2, "little"), (8081).to_bytes(2, "little")]], flows()
      workstation.succeed(f"ip netns exec ctr ip addr del {sb4}/32 dev vb1", "systemctl stop alice-listen",
                          f"sysctl -w net.ipv4.conf.all.rp_filter={rp[0]} net.ipv4.conf.br0.rp_filter={rp[1]}")
      for p in ["udp 5300", "tcp 8080"]:
          status, out = as_user("alice", f"{netkit} revoke --name=claude-desktop {p}")
          assert status == 0, out

  with subtest("forwarding on the primary comes back after a change of all.forwarding reset it"):
      workstation.succeed("sysctl -w net.ipv4.conf.all.forwarding=1 net.ipv6.conf.all.forwarding=1",
                          "sysctl -w net.ipv4.conf.all.forwarding=0 net.ipv6.conf.all.forwarding=0")
      workstation.wait_until_succeeds(f"[ \"$(cat /proc/sys/net/ipv{{4,6}}/conf/{primary}/forwarding)\" = \"$(printf '1\\n1')\" ]", timeout=10)
      assert "Forwarding back on" in workstation.succeed("journalctl -u sandbox-uplink --no-pager -o cat")
      assert reaches("${internet4}", 443) and reaches("${internet6}", 443)

  with subtest("Own hosts file"):
      workstation.succeed("grep -qw host-only.test /etc/hosts")
      hosts = in_sandbox("cat /etc/hosts")
      assert "host-only.test" not in hosts, hosts
      assert set(hosts.splitlines()) == {"127.0.0.1 localhost", "::1 localhost", "127.0.0.2 claude-desktop"}, hosts

  with subtest("No file under /etc or /.host-etc names the host"):
      host = workstation.succeed("cat /proc/sys/kernel/hostname").strip()
      named = in_sandbox("sh -c " + shlex.quote(f"grep -RlswF -- {host} /etc /.host-etc || true"))
      assert named.strip() == "", named
      in_sandbox("test ! -e /.host-etc/hosts -a ! -e /.host-etc/resolv.conf")

  with subtest("A file from the store, with what it references"):
      for d in ["/etc", "/home/alice/.config"]:
          assert in_sandbox(f"{d}/agent-sandbox-test/hello").strip() == "Hello, world!", d

  with subtest("A host GC leaves the sandbox's store paths and /etc alone"):
      root = "/run/user/1000/agent-sandbox/claude-desktop-store-roots"
      workstation.succeed(f"nix-store -q --roots $(readlink -e {root}) | grep -q '^{root} '")
      # By the root of each mount: nothing of the /etc of the host.
      mounts = {f[4]: f[3] for f in map(str.split, in_sandbox("cat /proc/self/mountinfo").splitlines())}
      from_host = {m for m, r in mounts.items() if m.startswith("/.host-etc/") and r.startswith("/etc/")}
      assert not from_host, from_host
      in_sandbox("test -s /etc/ssl/certs/ca-certificates.crt")

  with subtest("nettest.sh"):
      print(in_sandbox(f"nettest {' '.join(host_only)}"))

  with subtest("netns-netkit refuses other users' namespaces"):
      bob_ns = spawn("bob-ns", "bob", "/run/current-system/sw/bin/unshare -Urn")
      alice_in_bob_ns = spawn("alice-in-bob-ns", "alice", netns_pid=bob_ns)
      bob_in_alice_ns = spawn("bob-in-alice-ns", "bob", netns_pid=sandbox_pid)
      for pid, error in [
          (sandbox_pid, "belongs to uid 1000, not 1001"),
          # Only the process check stops these two: the netns is bob's.
          (alice_in_bob_ns, "belongs to uid 1000, not 1001"),
          # Only the owner check: the process is bob's.
          (bob_in_alice_ns, "is owned by uid 1000, not 1001"),
          ("$$", "shares the caller's network namespace"),
      ]:
          status, out = as_bob(f"sh -c {shlex.quote(f'exec {netkit} up --name=claude-desktop {pid}')}")
          assert status != 0 and error in out, f"netns-netkit up {pid}: {status} {out}"
      # The netns is owned by a user namespace of alice, below one root made and mapped her uid into, so she holds no
      # capability there. The ptrace check of the kernel on /proc/<pid>/ns/net already refuses her the process that
      # made it, so the target is one of hers in the host user namespace that root put in that netns.
      setup = ("u=/run/current-system/sw/bin; $u/unshare --user $u/sleep infinity & p=$!; $u/sleep 1;"
               " echo '1000 1000 1' >/proc/$p/uid_map; echo '100 100 1' >/proc/$p/gid_map;"
               " exec $u/nsenter -t $p -U --setuid 1000 --setgid 100 $u/unshare --user --net --map-root-user \"$@\"")
      under_root = spawn("alice-under-root", "root", f"/run/current-system/sw/bin/sh -c {shlex.quote(setup)} sh")
      # The wait of spawn also matches nsenter, which has sleep among its arguments, so wait for the exec into sleep.
      workstation.wait_until_succeeds(
          f"[ \"$(head -zn1 /proc/{under_root}/cmdline | tr -d '\\0')\" = /run/current-system/sw/bin/sleep ]",
          timeout=30,
      )
      alice_in_nested = spawn("alice-in-nested", "alice", netns_pid=under_root)
      status, out = as_user("alice", f"{netkit} up --name=claude-desktop {alice_in_nested}")
      assert status != 0 and "is owned by uid 0, not 1000" in out, f"netns-netkit up {alice_in_nested}: {status} {out}"
      workstation.succeed("systemctl stop alice-in-nested alice-under-root")
      # It holds the netns of the sandbox.
      workstation.succeed("systemctl stop bob-in-alice-ns")
      # bob already runs 16 sandboxes: 15 registered and a primary of an up killed before it pinned (rt is 1001 in
      # base 36). sandbox-uplink deletes that primary after a grace of 30 seconds.
      workstation.succeed("for i in $(seq 15); do mkdir /run/sandbox-uplink/1001-n$i; done",
                          "ip link add sbx-rt-0rphan00 type netkit")
      status, out = as_bob(f"{netkit} up --name=claude-desktop {bob_ns}")
      assert status != 0 and "runs 16 sandboxes already" in out, out
      workstation.succeed("rmdir /run/sandbox-uplink/1001-n*")
      workstation.wait_until_fails("ip link show sbx-rt-0rphan00", timeout=60)
      uplink_log = workstation.succeed("journalctl -u sandbox-uplink --no-pager -o cat")
      assert "Deleting a primary without pins" in uplink_log, uplink_log + workstation.execute(
          "sleep 2; journalctl --no-pager -o verbose -g 'Deleting a primary without pins'")[1]
      status, out = as_bob(f"{netkit} up --name=claude-desktop {bob_ns}")
      assert status == 0, out
      workstation.succeed(f"nsenter -t {bob_ns} -n ip -d link show eth0 | grep -q netkit", "test -d /run/sandbox-uplink/1001-claude-desktop")
      bob4 = out.split()[-2]
      # alice-in-bob-ns holds it too.
      workstation.succeed("systemctl stop bob-ns alice-in-bob-ns")
      workstation.wait_until_fails("test -e /run/sandbox-uplink/1001-claude-desktop", timeout=30)
      workstation.fail(f"bpftool map lookup pinned /run/sandbox-uplink/sandboxes key {key(bob4)}")

  with subtest("host-only netkit accepts granted connections but has no uplink"):
      name = "claude-desktop-hostonly"
      launch(name, f"/home/alice/.local/share/agent-sandbox/{name}/home")
      def hostonly_cmd(cmd):
          return alice_cmd(f"/etc/profiles/per-user/alice/bin/{name} --exec {cmd}")
      workstation.fail(hostonly_cmd("test -s /etc/resolv.conf"))
      for host in ["${routerIP}", "${internet4}", "${internet6}"]:
          assert reaches(host, 443), host
          assert not reaches(host, 443, hostonly_cmd), host
      workstation.succeed(hostonly_cmd("sh -c 'setsid python3 -m http.server 8080 --bind :: >/dev/null 2>&1 </dev/null &'"))
      workstation.wait_until_succeeds(hostonly_cmd(tcp_connect("::1", 8080)), timeout=30)
      status, out = as_user("alice", f"{netkit} addr --name={name}")
      assert status == 0, out
      local4, local6 = out.split()
      for addr in [local4, local6]:
          workstation.fail(f"bpftool map lookup pinned /run/sandbox-uplink/sandboxes key {key(addr)}")
      assert not curl("alice", local4)
      status, out = as_user("alice", f"{netkit} grant --name={name} tcp 8080")
      assert status == 0, out
      assert curl("alice", local4) and curl("alice", f"[{local6}]")
      status, out = as_user("alice", f"{netkit} revoke --name={name} tcp 8080")
      assert status == 0, out
      assert not curl("alice", local4)
      workstation.succeed(f"systemctl --user -M alice@ stop {name}-app")

  with subtest("the launcher's supervise, which follows the theme, is the app's unit and ends it"):
      workstation.succeed("systemctl stop sandbox-uplink")
      main = workstation.succeed("systemctl --user -M alice@ show -P MainPID claude-desktop-app").strip()
      assert "launcher\x00supervise\x00" in workstation.succeed(f"cat /proc/{main}/cmdline"), main
      workstation.succeed("systemctl --user -M alice@ kill --kill-whom=main claude-desktop-app")
      workstation.wait_until_fails("systemctl --user -M alice@ -q is-active claude-desktop-app", timeout=30)
      workstation.wait_until_fails("pgrep -u alice -f 'launcher supervise'", timeout=30)
      workstation.wait_until_fails("pgrep -u alice subid-broker", timeout=30)
      workstation.fail("ls /run/user/1000/agent-sandbox/subid-broker-*.sock")
      workstation.wait_until_fails("systemctl --user -M alice@ -q is-active claude-desktop-subid", timeout=30)
      # sandbox-uplink is stopped, so only the ExecStopPost of the unit can have removed these.
      workstation.wait_until_fails(f"test -e {pins}", timeout=30)
      workstation.fail(f"ip link show {primary}")
      for a in [sb4, sb6]:
          workstation.fail(f"bpftool map lookup pinned /run/sandbox-uplink/sandboxes key {key(a)}")
      workstation.succeed("systemctl start sandbox-uplink")
      workstation.wait_until_succeeds("test -e /tmp/hook-stop-1000-claude-desktop", timeout=30)
      got, fields = hook_status("/tmp/hook-stop-1000-claude-desktop")
      assert "args=stop 1000 claude-desktop" in got and fields["CapEff"] == ["0000000000000000"], got

  with subtest("a launcher without a network or the open-uri and notifications features: lo and the device its hooks set up, no netkit pair, no DNS, no link opened or notification posted on the host"):
      launch("claude-desktop-offline", "/home/alice/.local/share/agent-sandbox/claude-desktop-offline/home")
      def offline_cmd(cmd):
          return alice_cmd(f"/etc/profiles/per-user/alice/bin/claude-desktop-offline --exec {cmd}")
      links = workstation.succeed(offline_cmd("ip -o link show")).strip().splitlines()
      assert [l.split(":")[1].strip() for l in links] == ["lo", "mesh-1000"] and ",UP," in links[0], links
      assert "10.98.0.1/32" in workstation.succeed(offline_cmd("ip -o addr show dev mesh-1000"))
      # Its /sys a read-only tmpfs with the CPUs bound in, and the cgroup on top.
      tops = top_mounts(lambda c: workstation.succeed(offline_cmd(c)))
      assert tops["/sys"]["type"] == "tmpfs" and "ro" in tops["/sys"]["opts"], tops["/sys"]
      assert tops["/sys/devices/system/cpu"]["type"] == "sysfs" and tops["/sys/fs/cgroup"]["type"] == "cgroup2", tops
      assert sorted(workstation.succeed(offline_cmd("ls /sys")).split()) == ["devices", "fs"]
      workstation.succeed(offline_cmd("cat /sys/devices/system/cpu/online"))
      workstation.succeed(offline_cmd("python3 -c " + shlex.quote(
          "import socket; s = socket.create_server(('127.0.0.1', 0)); socket.create_connection(s.getsockname(), 3)")))
      routes = workstation.succeed(offline_cmd("ip -4 route show")) + workstation.succeed(offline_cmd("ip -6 route show default"))
      assert "10.98.0.0/16 dev mesh-1000" in routes and len(routes.strip().splitlines()) == 1, routes
      for host in ["${routerIP}", "${internet4}", "${internet6}"]:
          workstation.fail(offline_cmd(tcp_connect(host, 443)))
      workstation.fail("ip -o link show | grep sbx-")
      workstation.fail("test -e /run/sandbox-uplink/1000-claude-desktop-offline")
      stop = workstation.succeed("systemctl --user -M alice@ show -P ExecStopPost claude-desktop-offline-app")
      assert "netns-netkit" not in stop and "sandbox-hooks stop --name=claude-desktop-offline" in stop, stop
      assert workstation.succeed("cat /tmp/hook-nocaps-1000-claude-desktop-offline").startswith(
          "args=start 1000 claude-desktop-offline")
      workstation.fail(offline_cmd("test -s /etc/resolv.conf"))
      journal = workstation.succeed("journalctl --namespace=claude-desktop-offline --no-pager")
      assert "step=sandbox" in journal and "step=network" in journal and "No DNS" not in journal, journal
      status, out = workstation.execute(offline_cmd("xdg-open https://example.test/from-offline") + " 2>&1")
      assert status != 0 and "AccessDenied" in out and "open-uri feature" in out, f"xdg-open without open-uri: {status} {out}"
      def offline_portal(method, *args):
          q = " ".join(shlex.quote(a) for a in args)
          return workstation.execute(offline_cmd(
              f"{gdbus} call --session --dest org.freedesktop.portal.Desktop"
              f" --object-path /org/freedesktop/portal/desktop --method {method} {q}"
          ) + " 2>&1")
      status, out = offline_portal("org.freedesktop.portal.OpenURI.OpenURI", "", "https://example.test/from-offline",
                                   "@a{sv} {}")
      assert status != 0 and "AccessDenied" in out, f"OpenURI without open-uri: {status} {out}"
      workstation.fail("grep -q from-offline /run/user/1000/fake-portal-uris")
      status, out = offline_portal("org.freedesktop.portal.Notification.AddNotification", "from-offline",
                                   "@a{sv} {'title': <'from-offline'>}")
      assert status != 0 and "AccessDenied" in out, f"AddNotification without notifications: {status} {out}"
      workstation.fail("grep -q from-offline /run/user/1000/fake-portal-notifications")
      status, out = offline_portal("org.freedesktop.DBus.Properties.GetAll", "org.freedesktop.portal.Notification")
      assert status == 0 and "version" in out, f"Properties.GetAll without notifications: {status} {out}"
      status, out = offline_portal("org.freedesktop.portal.Settings.ReadOne", "org.freedesktop.appearance", "color-scheme")
      assert status == 0, f"Settings.ReadOne without the features: {status} {out}"

  with subtest("audio from a sandbox with a machine id of its own: the PulseAudio server of PipeWire takes its stream"):
      assert workstation.succeed(offline_cmd("cat /etc/machine-id")) != workstation.succeed("cat /etc/machine-id")
      as_alice("${pkgs.pulseaudio}/bin/pactl load-module module-null-sink sink_name=probe")
      out = workstation.succeed(offline_cmd("/etc/agent-sandbox-test/audio --device=probe"))
      assert "Server Name: PulseAudio (on PipeWire" in out, out
''
