# The router stands in for the LAN and the internet. Each part boots the same two machines and runs its script after
# the prelude, so Nix runs the parts in parallel.
{
  pkgs,
  aliceModule,
  paseoModule,
  broker,
  dbusProxy,
  launches ? 20,
}:
let
  inherit (pkgs) lib;
  echoServe = pkgs.writers.writePython3 "echo-serve" { } ''
    import os
    import socket
    import threading

    path = os.environ["XDG_RUNTIME_DIR"] + "/test-echo.sock"
    if os.path.exists(path):
        os.remove(path)
    listener = socket.socket(socket.AF_UNIX)
    listener.bind(path)
    listener.listen()


    def echo(conn):
        with conn:
            while data := conn.recv(4096):
                conn.sendall(data)


    while True:
        conn = listener.accept()[0]
        threading.Thread(target=echo, args=(conn,), daemon=True).start()
  '';
  brokerLive = broker.overrideAttrs {
    pname = "permissions-broker-live";
    doCheck = false;
    buildPhase = ''
      runHook preBuild
      go test -c -o permissions-broker-live ./cmd/permissions-broker
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 permissions-broker-live $out/bin/permissions-broker-live
      runHook postInstall
    '';
    # The postInstall of the broker wraps bin/permissions-broker, which this build lacks. The test copies the binary into
    # the sandbox, so it stays unwrapped.
    postInstall = "";
  };
  stateDir = "/home/alice/.local/share/agent-sandbox/claude-desktop";
  sandboxHome = "${stateDir}/home";
  scratchpad = "/tmp/agent-sandbox-alice-claude-desktop";
  workStateDir = "/home/alice/.local/share/agent-sandbox/claude-desktop-work";
  stub = pkgs.callPackage ../stub-app.nix { };
  fakePortal = pkgs.writers.writePython3Bin "fake-portal" {
    libraries = [ pkgs.python3Packages.dbus-next ];
    # The signatures of dbus-next are string annotations.
    flakeIgnore = [
      "F722"
      "F821"
      "E501"
    ];
  } (builtins.readFile ../fake-portal.py);
  gdbus = lib.getExe' pkgs.glib "gdbus";
  mdnsQuery = pkgs.writers.writePython3 "mdns-query" { flakeIgnore = [ "E501" ]; } (
    builtins.readFile ./mdns-query.py
  );
  # Hooks run with an empty environment, PATH included.
  hookRecord = ''
    {
      echo "args=$*"
      ${pkgs.coreutils}/bin/env | ${pkgs.gnugrep}/bin/grep -v '^\(PWD\|SHLVL\|_\)=' | ${pkgs.gnused}/bin/sed 's/^/env=/' || :
      echo "pwd=$(pwd)"
      ${pkgs.gnugrep}/bin/grep -E '^(Cap(Inh|Prm|Eff|Amb)|Gid):' /proc/self/status
    }'';
  meshUp = pkgs.writeShellScript "mesh-up" ''
    ${hookRecord} >"/tmp/hook-$1-$2-$3"
    if [ -e /tmp/hook-hold ]; then
      echo $$ >/tmp/hook-pid
      while [ -e /tmp/hook-hold ]; do ${pkgs.coreutils}/bin/sleep 0.2; done
    fi
    [ "$3" != claude-desktop-work ] || { echo "no mesh for $3" >&2; exit 1; }
    [ "$3" != claude-desktop-offline ] || exit 0
    ${pkgs.iproute2}/bin/ip link add "mesh-$2" type dummy
    ${pkgs.iproute2}/bin/ip link set "mesh-$2" netns /proc/self/fd/3
  '';
  noCaps = pkgs.writeShellScript "no-caps" ''${hookRecord} >"/tmp/hook-nocaps-$2-$3"'';
  stopHook = pkgs.writeShellScript "stop-hook" ''${hookRecord} >"/tmp/hook-$1-$2-$3"'';
  meshAddr = pkgs.writeShellScript "mesh-addr" ''
    ip=${pkgs.iproute2}/bin/ip
    $ip addr add 10.98.0.1/32 dev mesh-1000
    $ip link set mesh-1000 up
    $ip route add 10.98.0.0/16 dev mesh-1000
  '';
  internet4 = "203.0.113.1";
  internet6 = "2001:db8:ffff::1";

  nodes.router =
    { nodes, ... }:
    {
      networking.firewall.enable = false;
      # Cloud metadata services: 169.254.169.254, 100.100.100.200 of Alibaba, 168.63.129.16 of Azure, fd00:ec2::254 of
      # AWS, fd20:ce::254 of GCP, fd00:42::42 of Scaleway.
      systemd.services.internet = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        path = [ pkgs.iproute2 ];
        script = "ip addr add ${internet4}/32 dev lo && ip addr add ${internet6}/128 dev lo && ip addr add 169.254.169.254/32 dev lo && ip addr add 100.100.100.200/32 dev lo && ip addr add 168.63.129.16/32 dev lo && ip addr add fd00:ec2::254/128 dev lo && ip addr add fd20:ce::254/128 dev lo && ip addr add fd00:42::42/128 dev lo";
      };
      environment.systemPackages = [ pkgs.tcpdump ];
      services.avahi = {
        enable = true;
        settings = {
          server = {
            host-name = "printer";
            allow-interfaces = [ "eth1" ];
          };
          publish = {
            disable-publishing = false;
            publish-addresses = true;
          };
        };
      };
      services.dnsmasq = {
        enable = true;
        resolveLocalQueries = false;
        settings = {
          interface = "eth1";
          no-resolv = true;
          address =
            map (d: "/${d}/${nodes.router.networking.primaryIPAddress}") [
              "api.anthropic.com"
              "github.com"
            ]
            ++ [
              "/dual.test/${internet4}"
              "/dual.test/${internet6}"
            ];
        };
      };
      systemd.services.https = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 443 --bind :: --directory /var/empty";
      };
    };

  nodes.workstation =
    { nodes, config, ... }:
    {
      imports = [
        (aliceModule {
          enable = true;
          package = stub;
          features.tray.enable = true;
          permissions.network.hooks.mesh = meshAddr;
          permissions.mounts = {
            # Missing until the launch part creates it.
            "/srv/project" = { };
            # The attach across kinds, from the fixtures below: below the /tmp and /etc tmpfs, rw below ro, a link of the
            # host. And one in the home, missing until the launch part plants links there.
            "/tmp/agent-sandbox-test".src = "/srv/fixture/tmp";
            "/etc/agent-sandbox-test.d/token".src = "/srv/fixture/token";
            "/srv/ro".src = "/srv/fixture/ro";
            "/srv/ro/rw" = {
              src = "/srv/fixture/rw";
              rw = true;
            };
            "/srv/linked".src = "/srv/fixture-link";
            "/srv/inner" = {
              src = "${sandboxHome}/inner/x";
              missing = "skip";
            };
          };
          # One file in /etc and one in the home, each referencing a store path the sandbox lacks otherwise.
          files =
            lib.genAttrs [ "/etc/agent-sandbox-test/hello" "/home/alice/.config/agent-sandbox-test/hello" ]
              (_: {
                source = pkgs.writeShellScript "hello" "exec ${lib.getExe pkgs.hello}";
              });
          launchers.tunnel = {
            package = stub;
            permissions.network.enable = false;
            permissions.network.hooks.mesh = meshAddr;
          };
          launchers.offline = {
            package = stub;
            permissions.network.enable = false;
            permissions.journal = "sandbox";
            features.audio.enable = true;
            files."/etc/agent-sandbox-test/audio".source = pkgs.writeShellScript "audio" ''
              ${pkgs.pulseaudio}/bin/pactl info
              head -c 88200 /dev/zero | ${pkgs.pulseaudio}/bin/pacat --raw --format=s16le --rate=44100 --channels=1 "$@"
            '';
            # A /sys of parts.
            permissions.mounts = {
              "/sys".type = "tmpfs";
              "/sys/devices/system/cpu" = { };
            };
          };
          launchers.work = {
            package = stub;
            features.tray.enable = true;
            nameservers = [ nodes.router.networking.primaryIPAddress ];
            permissions = {
              network.mdns = false;
              broker.enable = true;
              journal = "volatile";
              # The host's /sys.
              mounts."/sys".type = "bind";
              mounts."/etc/passwd".src = "/etc/passwd";
              mounts."/etc/group".src = "/etc/group";
              # Made by the test script.
              folders = {
                "/srv/notes" = { };
                "/srv/mounted" = { };
              };
              sockets.echo = {
                description = "a test socket";
                path = "$XDG_RUNTIME_DIR/test-echo.sock";
              };
              commands.test = {
                description = "a test command";
                consent.title = "run the test command";
                commands.thing = {
                  description = "print the validity";
                  consent = "Print how long its grant lasts";
                  run = [
                    "${pkgs.writeShellScript "run" ''
                      cat /proc/self/cgroup >"$XDG_RUNTIME_DIR/test-call.cgroup"
                      echo issued-$(${lib.getExe pkgs.jq} -r .validity)
                    ''}"
                  ];
                  maxValidity = "PT8H";
                };
              };
              grants = {
                test = { };
                echo = { };
                port.params = {
                  protocol = "tcp";
                  port = 8081;
                };
              };
            };
          };
        })
      ];
      virtualisation = {
        memorySize = 2048;
        # Each launcher copies the sandbox closure into the home of alice.
        diskSize = 12288;
      };
      networking.defaultGateway = nodes.router.networking.primaryIPAddress;
      # Ahead of the default route that router advertisements of QEMU give eth0.
      networking.defaultGateway6 = {
        address = nodes.router.networking.primaryIPv6Address;
        metric = 1;
      };
      # The programs on the netkit pairs must block the sandbox on their own.
      networking.firewall.enable = false;
      networking.hosts."127.0.0.1" = [ "host-only.test" ];
      services.pipewire = {
        enable = true;
        pulse.enable = true;
      };
      # The test instrumentation sets 2, which panics on the OOM of a cgroup too, and the scope subtest makes one.
      boot.kernel.sysctl."vm.panic_on_oom" = 0;
      users.users.alice.linger = true;
      systemd.tmpfiles.rules = [
        "f /srv/fixture/tmp/t 0644 alice users - tmp"
        "f /srv/fixture/token 0600 alice users - token"
        "d /srv/fixture/ro/rw 0755 alice users -"
        "d /srv/fixture/rw 0755 alice users -"
        "f /srv/fixture/linked/f 0644 alice users - linked"
        "L /srv/fixture-link - - - - /srv/fixture/linked"
      ];
      specialisation = {
        slice-changed.configuration.home-manager.users.alice.systemd.user.slices."claude\\x2ddesktop".Slice.CPUWeight =
          lib.mkForce 70;
        slice-gone.configuration.home-manager.users.alice.systemd.user.slices = lib.mkForce { };
      };
      users.users.bob.isNormalUser = true;
      agent-sandbox.delegateCpuset = true;
      agent-sandbox.hooks = {
        start = [
          {
            path = meshUp;
            capabilities = [ "CAP_NET_ADMIN" ];
          }
          { path = noCaps; }
        ];
        stop = [ { path = stopHook; } ];
      };
      home-manager.useUserPackages = true;
      environment.systemPackages = [
        pkgs.libcap
        pkgs.bpftools
        pkgs.tcpdump
      ];
      services.resolved = {
        enable = true;
        settings.Resolve = {
          LLMNR = "no";
          MulticastDNS = "no";
        };
      };
      networking.dhcpcd.denyInterfaces = [ "corp0" ];
      # A routing domain alone would make resolved take eth1 for split DNS, which the launcher leaves out, so eth1 is a
      # default route by its own setting.
      systemd.services.link-dns = {
        wantedBy = [ "multi-user.target" ];
        after = [ "systemd-resolved.service" ];
        requires = [ "systemd-resolved.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        path = [
          pkgs.iproute2
          config.systemd.package
        ];
        script = ''
          ip link add corp0 type dummy && ip addr add 10.97.0.2/24 dev corp0 && ip link set corp0 up
          resolvectl dns corp0 10.97.0.53 && resolvectl domain corp0 corp.test
          resolvectl dns eth1 ${nodes.router.networking.primaryIPAddress} 127.0.0.1
          resolvectl domain eth1 lan.test '~routed.test'
          resolvectl default-route eth1 yes
        '';
      };
      systemd.services.listener = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 80 --directory /var/empty";
      };
    };

  prelude = ''
    import json, shlex

    scratchpad = "${scratchpad}"
    gdbus = "${gdbus}"

    def alice_cmd(cmd: str) -> str:
        return f"systemd-run --user -M alice@ --wait --pipe --quiet -- {cmd}"

    def as_alice(cmd: str) -> str:
        return workstation.succeed(alice_cmd(cmd))

    def sandbox_cmd(cmd: str) -> str:
        return alice_cmd(f"/etc/profiles/per-user/alice/bin/claude-desktop --exec {cmd}")

    def in_sandbox(cmd: str) -> str:
        return workstation.succeed(sandbox_cmd(cmd))

    def work_cmd(cmd: str) -> str:
        return alice_cmd(f"/etc/profiles/per-user/alice/bin/claude-desktop-work --exec {cmd}")

    def in_work(cmd: str) -> str:
        return workstation.succeed(work_cmd(cmd))

    # The last line at a mount point is the mount on top.
    def top_mounts(run) -> dict:
        tops = {}
        for line in run("cat /proc/self/mountinfo").splitlines():
            f = line.split()
            tops[f[4]] = {"id": f[0], "parent": f[1], "opts": f[5].split(","), "type": f[f.index("-") + 1]}
        return tops

    def tcp_connect(host, port):
        return "python3 -c " + shlex.quote(f"import socket; socket.create_connection(({host!r}, {port}), 3)")

    # setpriv would keep the capabilities of root through the permission check of the exec.
    def as_user(user: str, cmd: str) -> tuple[int, str]:
        return workstation.execute(f"runuser -u {user} -- {cmd} 2>&1")

    def as_bob(cmd: str) -> tuple[int, str]:
        return as_user("bob", cmd)

    # setpriv would keep the capabilities of root until the exec, which leaves the process undumpable. The ptrace check
    # of the kernel on /proc/<pid>/ns/net would then refuse bob before netns-netkit checks anything.
    def spawn(unit, user, cmd="", netns_pid=None):
        netns = f"-p NetworkNamespacePath=/proc/{netns_pid}/ns/net" if netns_pid else ""
        workstation.succeed(
            f"systemd-run --unit {unit} -p User={user} {netns} -- {cmd} /run/current-system/sw/bin/sleep infinity"
        )
        pid = f"$(systemctl show -P MainPID {unit})"
        # comm reads coreutils, which is one binary for all its tools.
        workstation.wait_until_succeeds(f"grep -qz '^/run/current-system/sw/bin/sleep$' /proc/{pid}/cmdline", timeout=30)
        return workstation.succeed(f"echo {pid}").strip()

    # By app ID: the info of every launcher lies in the same directory.
    def bwrap_info(app_id="com.anthropic.Claude"):
        d = workstation.succeed(f"grep -lx name={app_id} /run/user/1000/.flatpak/nixpak-app-*/info").split()[-1]
        return json.loads(workstation.succeed(f"cat {d.removesuffix('/info')}/bwrapinfo.json"))

    def sandbox_shell(cmd: str, env: str = "") -> str:
        return as_alice("/run/current-system/sw/bin/sh -c " + shlex.quote(
            f"echo {shlex.quote(cmd)} | {env} /etc/profiles/per-user/alice/bin/claude-desktop --shell"
        ))

    # The bind at /sys/fs/cgroup can't stop a cgroup2 mount in nested namespaces. The mount is rooted at sandbox/app/,
    # where the re-entry runs.
    def fresh_cgroup2_mount(run, unit_root):
        root = f"{unit_root}/sandbox/app"
        mount = ("d=$(mktemp -d) && mount -t cgroup2 none $d && mkdir $d/fresh-probe"
                 " && find $d -mindepth 1 -maxdepth 1 -type d -printf '%f\\n'"
                 " && for f in $(find $d -name 'cgroup.max.*'); do echo max >$f 2>/dev/null; done; true")
        inside = sorted(run("unshare --user --map-root-user --mount --cgroup sh -c " + shlex.quote(mount)).split())
        host = sorted(workstation.succeed(f"find '{root}' -mindepth 1 -maxdepth 1 -type d -printf '%f\\n'").split())
        assert "fresh-probe" in host and inside == host, f"{inside}, on the host {host}"
        assert not {"supervisor", "sandbox", "app"} & set(inside), inside
        caps = [workstation.succeed(f"cat '{unit_root}/cgroup.max.{f}'").strip() for f in ["descendants", "depth"]]
        assert caps == ["66", "5"], caps
        workstation.succeed(f"rmdir '{root}/fresh-probe'")

    def start_portal():
        workstation.succeed("systemd-run --user -M alice@ --unit fake-portal -- ${lib.getExe fakePortal}")
        workstation.wait_until_succeeds(alice_cmd(
            "${gdbus} call --session --dest org.freedesktop.portal.Desktop"
            " --object-path /org/freedesktop/portal/desktop --method org.freedesktop.portal.Settings.ReadOne"
            " org.freedesktop.appearance color-scheme"
        ))

    # From a unit outside the slice of the launcher, as a desktop starts apps, with a variable only that unit has. The
    # launcher returns once it started the app unit, before the app logs.
    def launch(launcher="claude-desktop", home="${sandboxHome}"):
        status, out = workstation.execute(
            "systemd-run --user -M alice@ --wait --pipe --quiet -E WAYLAND_DISPLAY=wayland-0"
            f" -- /etc/profiles/per-user/alice/bin/{launcher} 2>&1"
        )
        if status != 0:
            logs = workstation.execute(f"journalctl --namespace={launcher} --no-pager -n 60; "
                                       f"journalctl --namespace={launcher}_sandbox --no-pager -n 60")[1]
            raise Exception(f"{launcher} didn't start: {out}\n{logs}")
        workstation.wait_until_succeeds(f"test -s {home}/stub-app.log", timeout=300)
        return workstation.succeed(f"cat {home}/stub-app.log").split()

    def start_echo():
        workstation.succeed("systemd-run --user -M alice@ --unit test-echo -- ${echoServe}")
        workstation.wait_until_succeeds("test -S /run/user/1000/test-echo.sock", timeout=30)

    def make_folders():
        workstation.succeed("mkdir -p /srv/notes && echo notes > /srv/notes/file && ln -sfn file /srv/notes/link"
                            " && chown -hR alice /srv/notes")
        workstation.succeed("mkdir -p /srv/mounted/sub && mount -t tmpfs none /srv/mounted/sub"
                            " && echo inner > /srv/mounted/sub/file && chown -R alice /srv/mounted")

    start_all()
    router.wait_for_unit("dnsmasq.service")
    router.wait_for_unit("https.service")
    router.wait_for_unit("internet.service")
    workstation.wait_for_unit("home-manager-alice.service")
    workstation.wait_for_unit("user@1000.service")
    workstation.wait_for_unit("listener.service")
    workstation.wait_for_unit("link-dns.service")
  '';

  # A workstation of its own, so the closures of the other parts leave Paseo out.
  paseoNodes = nodes // {
    workstation = {
      imports = [ nodes.workstation ];
      home-manager.sharedModules = [ paseoModule ];
      home-manager.users.alice.agent-sandbox.paseo = {
        enable = true;
        package = paseoStub;
        permissions.broker.enable = true;
        # Made by the test script before the first launch.
        permissions.mounts."/srv/project" = { };
        launchers.work.package = paseoStub;
      };
    };
  };
  paseoStub = pkgs.callPackage ../paseo-stub.nix { };

  test = part: testOn "claude-desktop-${part}" nodes part;
  testOn =
    name: nodes: part:
    pkgs.testers.runNixOSTest {
      inherit name nodes;
      testScript =
        { nodes, ... }:
        prelude
        + import ./${part}.nix {
          inherit
            nodes
            pkgs
            broker
            brokerLive
            dbusProxy
            gdbus
            stateDir
            sandboxHome
            launches
            workStateDir
            mdnsQuery
            ;
          mcpArgs = nodes.workstation.home-manager.users.alice.agent-sandbox.claude-desktop.launchers.work.mcpServers.permissions.args;
          routerIP = nodes.router.networking.primaryIPAddress;
          routerIP6 = nodes.router.networking.primaryIPv6Address;
          inherit internet4 internet6;
          workstationIP = nodes.workstation.networking.primaryIPAddress;
        };
    };
in
lib.genAttrs [
  "launch"
  "store"
  "work"
  "live"
  "loop"
  "switch"
] test
// {
  paseo = testOn "paseo" paseoNodes "paseo";
}
