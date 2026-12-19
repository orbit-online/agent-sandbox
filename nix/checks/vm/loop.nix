# Without the reaper patch, the launcher of nixpak panics in some launches with "waitid: no child processes".
{ sandboxHome, launches, ... }:
''
  start_portal()
  workstation.succeed("mkdir -p /srv/project")
  n = ${toString launches}
  applog = "${sandboxHome}/stub-app.log"
  failed = []
  with subtest(f"{n} launches of the default launcher"):
      for i in range(n):
          workstation.succeed(f"rm -f {applog}")
          workstation.execute(
              "systemd-run --user -M alice@ --wait --pipe --quiet -E WAYLAND_DISPLAY=wayland-0"
              " -- /etc/profiles/per-user/alice/bin/claude-desktop"
          )
          workstation.wait_until_succeeds(
              f"test -s {applog} || ! systemctl --user -M alice@ -q is-active claude-desktop-app", timeout=300
          )
          if workstation.execute(f"test -s {applog}")[0] != 0:
              failed.append(i)
              print(f"launch {i} failed:\n" + workstation.succeed("journalctl --namespace=claude-desktop_sandbox _UID=1000 --no-pager -n 40 -o cat"))
          workstation.execute("systemctl --user -M alice@ kill --kill-whom=main -s KILL claude-desktop-app")
          workstation.wait_until_succeeds("! systemctl --user -M alice@ -q is-active claude-desktop-app", timeout=60)
          workstation.execute("systemctl --user -M alice@ reset-failed claude-desktop-app")
          workstation.wait_until_succeeds("! pgrep -x bwrap", timeout=60)
      panics = workstation.succeed("journalctl --namespace=claude-desktop_sandbox _UID=1000 --no-pager -o cat | grep -c 'waitid: no child' || true").strip()
      print(f"loop: {n - len(failed)} of {n} launches ok, failed: {failed}, waitid panics: {panics}")
      assert not failed, f"{len(failed)} of {n} launches failed: {failed}"
''
