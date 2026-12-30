{
  self,
  inputs,
  pkgs,
}:
let
  inherit (pkgs) lib;
  aliceModule = cfg: {
    imports = [
      inputs.home-manager.nixosModules.home-manager
      self.nixosModules.agent-sandbox
      # Twice, as a consumer may import it.
      self.nixosModules.agent-sandbox
    ];
    system.stateVersion = "26.05";
    hardware.graphics.enable = true;
    users.users.alice.isNormalUser = true;
    home-manager.sharedModules = [
      self.homeModules.claude-desktop
      self.homeModules.claude-desktop
    ];
    home-manager.users.alice = {
      home.stateVersion = "26.05";
      agent-sandbox.claude-desktop = cfg;
    };
  };
  nixos =
    cfg:
    inputs.nixpkgs.lib.nixosSystem {
      inherit (pkgs.stdenv.hostPlatform) system;
      modules = [
        (aliceModule cfg)
        {
          boot.loader.grub.enable = false;
          # Where the nvidia module of nixpkgs links it, for the gpu feature to bind. Not in aliceModule: the VM
          # workstation shares that, and none of its launchers has gpu on.
          environment.etc."egl/egl_external_platform.d".source = "/run/opengl-driver/share/egl/egl_external_platform.d/";
          fileSystems."/" = {
            device = "none";
            fsType = "tmpfs";
          };
        }
      ];
    };
  enabled = {
    enable = true;
    features.kvm.enable = true;
    features.gpu.enable = true;
    # Both come from features too, and must be bound once.
    permissions.devices = {
      "/dev/nvidiactl" = { };
      "/dev/kvm" = { };
    };
    extraPath = [ "/srv/bin" ];
    permissions.mounts = {
      "/srv/project".rw = true;
      "/srv/docs" = { };
      "/srv/hidden".mcp = false;
      "/home/alice/.claude".src = "/srv/claude";
    };
    files = {
      "/etc/agent-sandbox-test/hello".text = lib.getExe pkgs.hello;
      "/etc/agent-sandbox-test".source = pkgs.writeTextDir "other" "";
      "/srv/off" = {
        enable = false;
        text = "off";
      };
    };
    units = {
      "agent-sandbox-test.service" = "[Service]\nType=oneshot\nExecStart=${lib.getExe pkgs.hello}";
      "agent-sandbox-test.timer" = "[Timer]\nOnActiveSec=0";
    };
    launchers.work.permissions.mounts."/srv/work".rw = true;
  };
  system = nixos enabled;
  # A second app on the core, shaped unlike Claude Desktop: its program is not named as the app, and it has two
  # .desktop files, neither with Actions=.
  standInDescriptor = {
    name = "stand-in";
    appId = "org.example.StandIn";
    displayName = "Stand-in";
    agent = "The stand-in";
    description = "A stand-in app";
    environment = ./stand-in-environment.memo;
    modules = [
      (
        {
          config,
          sl,
          pkgs,
          launcherName,
          ...
        }:
        let
          stub = pkgs.callPackage ./stub-app.nix {
            program = "standin";
            desktopFiles = {
              "standin.desktop" = "[Desktop Entry]\nName=Stand-in\nExec=standin %U\nType=Application\n";
              "Standin-hidden.desktop" = "[Desktop Entry]\nName=Hidden\nExec=standin --hidden\nNoDisplay=true\n";
            };
          };
        in
        lib.mkMerge [
          (sl.keepInHome config launcherName [ ".stand-in" ] { })
          {
            build.app = sl.fhsAppOf config stub;
            build.wrapperPrelude = ''set -- --prelude "$@"'';
            build.desktop = {
              entries.Icon = "standin";
              actions.Other = {
                name = "Other";
                args = "--other";
              };
              icons = "${stub.unwrapped}/share/icons";
            };
          }
        ]
      )
    ];
  };
  standInApp = over: import ../home/sandbox { inherit inputs; } (standInDescriptor // over);
  withStandInCfg =
    over: cfg:
    system.extendModules {
      modules = [
        {
          home-manager.sharedModules = [ (standInApp over) ];
          home-manager.users.alice = lib.mkMerge [
            {
              agent-sandbox.${(standInDescriptor // over).name} = {
                enable = true;
                launchers.work = { };
              };
            }
            cfg
          ];
        }
      ];
    };
  withStandIn = name: withStandInCfg { inherit name; } { };
  withPaseoCfg =
    cfg: hmCfg:
    system.extendModules {
      modules = [
        {
          home-manager.sharedModules = [
            self.homeModules.paseo
            self.homeModules.paseo
          ];
          home-manager.users.alice = lib.mkMerge [
            { agent-sandbox.paseo = { enable = true; } // cfg; }
            hmCfg
          ];
        }
      ];
    };
  withPaseo = cfg: withPaseoCfg cfg { };
  paseoPlugin =
    name:
    pkgs.writeTextDir "paseo-plugin.json" (
      builtins.toJSON {
        id = name;
        requirements.paseo = ">=0.8.0";
      }
    );
  paseoSystem = withPaseo {
    permissions.broker.enable = true;
    plugins.greet = paseoPlugin "greet";
    plugins.quiet = {
      source = paseoPlugin "quiet";
      enabled = false;
    };
    launchers.work.plugins.greet = "${paseoPlugin "work-greet"}";
    settings = {
      daemon.relay = {
        enabled = true;
        endpoint = "relay.example.org:443";
        useTls = true;
      };
      daemon.cors.allowedOrigins = [ "https://paseo.example.org" ];
      app.baseUrl = "https://paseo.example.org";
    };
  };
  paseo = paseoSystem.config.home-manager.users.alice.agent-sandbox.paseo;
  sandboxNameMax = lib.toInt (
    builtins.head (
      builtins.match ".*\nconst sandboxNameMax = ([0-9]+)\n.*" (
        builtins.readFile ../../cmd/permissions-broker/socketpath_test.go
      )
    )
  );
  launcherNameMax = sandboxNameMax - lib.stringLength "claude-desktop-";
  alice = system.config.home-manager.users.alice;
  failedAssertions = sys: lib.filter (a: !a.assertion) sys.config.home-manager.users.alice.assertions;
  withMcpCfg =
    mcp: cfg:
    (system.extendModules {
      modules = [
        {
          home-manager.users.alice = {
            programs.mcp = mcp;
            agent-sandbox.claude-desktop = cfg;
          };
        }
      ];
    }).config.home-manager.users.alice;
  withMcp = mcp: withMcpCfg mcp { };
  aliceMcp = withMcp {
    enable = true;
    servers = {
      plain.command = "/srv/bin/plain";
      secret = {
        command = "/srv/bin/secret";
        env.TOKEN.file = "/run/secrets/token";
      };
      off = {
        command = "/srv/bin/off";
        enabled = false;
      };
    };
  };
  ownGroup = system.extendModules {
    modules = [
      {
        users.users.alice.group = "alice";
        users.groups.alice = { };
      }
    ];
  };
  sandboxedOf =
    sys:
    lib.findFirst (
      p: p.name == "claude-desktop-sandboxed"
    ) null sys.config.home-manager.users.alice.home.packages;
  sandboxed = sandboxedOf system;
  dbusProxy = self.packages.${pkgs.stdenv.hostPlatform.system}.dbus-proxy;
  # patch-asar.sh on stub asars of each app shape it patches, and of two it must refuse. The app the checks build
  # predates some of these shapes.
  asarPatch =
    pkgs.runCommand "claude-desktop-asar-patch"
      {
        nativeBuildInputs = [
          pkgs.asar
          pkgs.jq
          pkgs.nodejs
        ];
      }
      ''
        pick='(Mx(iJr,!0)&&await nJr.probe()&&(this.backend=nJr),P.info("NotificationService initialized"))'
        # The tray icon picker before 5.1231, with a GNOME case, and from 5.1231.
        gnome='e||rk()==="gnome"||a.nativeTheme.shouldUseDarkColors?'
        dark='e||a.nativeTheme.shouldUseDarkColors?'
        manager='let{claudeCodeSessionManager:s}=await Promise.resolve().then((()=>require("./index.chunk-m.js"))).then((e=>e.t))'
        # From 5.1231 the chunk exports the manager itself.
        direct='let{claudeCodeSessionManager:s}=await Promise.resolve().then((()=>require("./index.chunk-m.js")))'
        other='let{claudeCodeSessionManager:s}=await Promise.resolve().then((()=>require("./index.chunk-o.js")))'
        app() {
          mkdir -p "$1/.vite/build"
          echo '{"main": "main.js"}' >"$1/package.json"
          echo '"use strict";' >"$1/main.js"
          echo "function c(e){return $4\"TrayIconLinux-Dark.png\":\"TrayIconLinux.png\"}" >>"$1/main.js"
          echo "nJr=new class{constructor(){this.telemetryName=\"freedesktop\"}};async function i(){$2}" \
            >"$1/.vite/build/index.chunk-x.js"
          echo "async function c(e,t,b){$3}" >"$1/.vite/build/index.chunk-c.js"
          echo 'exports.t={claudeCodeSessionManager:{}};exports.claudeCodeSessionManager={}' >"$1/.vite/build/index.chunk-m.js"
          cp "$1/.vite/build/index.chunk-m.js" "$1/.vite/build/index.chunk-o.js"
          touch "$1/stub.node"
          asar pack "$1" "$1.asar" --unpack '*.node'
        }
        patch() {
          rm -rf app app.asar app.asar.unpacked
          ASAR=$PWD/$1.asar DESKTOP_NAME=x.desktop READY=ready RELAUNCH=75 NOTIFY_JS=${../home/claude-desktop/notify.js} \
            out=$PWD/$1-patched.asar bash -euo pipefail ${../home/claude-desktop/patch-asar.sh}
        }
        app one "$pick" "$manager" "$gnome"
        patch one
        ! grep -qaF '"gnome"' one-patched.asar || { echo "the tray icon still picks white on GNOME" >&2; exit 1; }
        grep -qaF '(!1&&Mx(iJr,!0)&&await nJr.probe()&&(this.backend=nJr),' one-patched.asar ||
          { echo "the native notification backend can still be picked" >&2; exit 1; }
        asar extract one-patched.asar one-out
        grep -qF '"use strict";require("./.vite/build/agent-sandbox-notify.js");' one-out/main.js ||
          { echo "main doesn't require notify.js" >&2; exit 1; }
        grep -qF 'require("./index.chunk-m.js").t.claudeCodeSessionManager' one-out/.vite/build/agent-sandbox-notify.js
        node --check one-out/.vite/build/agent-sandbox-notify.js
        node --check one-out/main.js
        node ${./claude-desktop-notify.js} one-out/.vite/build/agent-sandbox-notify.js
        app two "$pick;$pick" "$manager" "$gnome"
        if patch two; then
          echo "patch-asar.sh took an app with two places picking the notification backend" >&2
          exit 1
        fi
        app three "$pick" "$manager;$other" "$gnome"
        if patch three; then
          echo "patch-asar.sh took an app with two ways to the session manager" >&2
          exit 1
        fi
        app four "$pick" "$direct" "$dark"
        patch four
        grep -qaF 'e||a.nativeTheme.shouldUseDarkColors?"TrayIconLinux-Dark.png"' four-patched.asar ||
          { echo "the tray icon picker of an app without a GNOME case changed" >&2; exit 1; }
        asar extract four-patched.asar four-out
        grep -qF 'require("./index.chunk-m.js").claudeCodeSessionManager' four-out/.vite/build/agent-sandbox-notify.js
        node --check four-out/.vite/build/agent-sandbox-notify.js
        touch $out
      '';
  aliceWork =
    (system.extendModules {
      modules = [
        {
          home-manager.users.alice = {
            agent-sandbox.claude-desktop.launchers.work = {
              permissions = {
                broker.enable = true;
                folders."/srv/notes" = { };
                folders."/srv/off".enable = false;
                sockets.agent = {
                  description = "an agent";
                  path = "$XDG_RUNTIME_DIR/agent.sock";
                };
                commands.vm = {
                  description = "a VM";
                  consent.title = "use the VM";
                  bounding.vm = {
                    type = "string";
                    description = "the VM";
                  };
                  commands.shot = {
                    description = "a screenshot";
                    consent = "Take screenshots";
                    result = "image/png";
                    run = [ "/srv/shot" ];
                  };
                };
                grants = {
                  agent = { };
                  vm.params.vm = "win11";
                  web = {
                    capability = "port";
                    params = {
                      protocol = "tcp";
                      port = 8081;
                    };
                  };
                  off = {
                    enable = false;
                    capability = "vm";
                    params.vm = "win10";
                  };
                };
              };
            };
          };
        }
      ];
    }).config.home-manager.users.alice;
  work = lib.findFirst (p: p.name == "claude-desktop-work-sandboxed") null aliceWork.home.packages;
  customDoc = sandboxedOf (
    nixos (enabled // { environmentFile = pkgs.writeText "custom-environment.md" "custom"; })
  );
  # app-pid.sh and app-run.sh as the module builds them, with stand-ins for systemd, which a build can't run: systemd-run
  # and systemd-cat pass on what they wrap with the variables each sets, journalctl follows nothing, fails --sync, as
  # the journald of the host does, and says when it catches up
  appPidStubbed =
    let
      script =
        file: vars:
        pkgs.writeShellApplication {
          name = lib.removeSuffix ".sh" file;
          text =
            lib.concatLines (lib.mapAttrsToList (n: v: "readonly ${n}=${lib.escapeShellArg v}") vars)
            + builtins.readFile (../home/sandbox + "/${file}");
        };
      wrap = var: pkgs.writeShellScript "wrap" ''
        while [[ $1 != -- ]]; do shift; done
        shift
        ${var} exec "$@"
      '';
      run = script "app-run.sh" {
        APP = "claude-desktop";
        IDENT = "claude-desktop";
        SYSTEMD = pkgs.writeShellScript "systemd" "exec ${lib.getExe' pkgs.coreutils "sleep"} infinity";
        USER_UNITS = "/var/empty";
        SYSTEMD_RUN = wrap "INVOCATION_ID=1";
        SYSTEMD_CAT = wrap "JOURNAL_STREAM=1:2";
        JOURNALCTL = pkgs.writeShellScript "journalctl" ''
          case " $* " in
          *" --sync "*) exit 1 ;;
          *" -f "*) exec ${lib.getExe' pkgs.coreutils "sleep"} infinity ;;
          *" -o cat "*) echo caught-up ;;
          esac
        '';
        ENV = lib.getExe' pkgs.coreutils "env";
        SETSID = lib.getExe' pkgs.util-linux "setsid";
        SLEEP = lib.getExe' pkgs.coreutils "sleep";
        TIMEOUT = lib.getExe' pkgs.coreutils "timeout";
      };
    in
    script "app-pid.sh" {
      APP_PID = "100";
      SETPRIV = lib.getExe' pkgs.util-linux "setpriv";
      RUN = lib.getExe run;
    };

  evalTests = {
    testAssertionsHold = {
      expr = failedAssertions system;
      expected = [ ];
    };
    testWorkAssertionsHold = {
      expr = lib.filter (a: !a.assertion) aliceWork.assertions;
      expected = [ ];
    };
    testWrapper = {
      expr = {
        inherit (system.config.security.wrappers.netns-netkit)
          source
          capabilities
          owner
          group
          permissions
          ;
      };
      expected = {
        source = lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.netns-netkit;
        capabilities = "cap_net_admin,cap_bpf+ep";
        owner = "root";
        group = "sandbox-uplink";
        permissions = "u+rx,g+xs,o+x";
      };
    };
    testNoWrapperWhenDisabled = {
      expr = (nixos { }).config.security.wrappers ? netns-netkit;
      expected = false;
    };
    testNetwork = {
      expr = {
        on =
          system.config.systemd.services ? sandbox-einat && system.config.systemd.services ? sandbox-uplink;
        off = (nixos { }).config.systemd.services ? sandbox-einat;
        inherit (system.config.networking.dhcpcd) denyInterfaces;
        inherit (system.config.networking.networkmanager) unmanaged;
      };
      expected = {
        on = true;
        off = false;
        denyInterfaces = [ "sbx-*" ];
        unmanaged = [ "interface-name:sbx-*" ];
      };
    };
    testUplinks =
      let
        c =
          (system.extendModules { modules = [ { agent-sandbox.network.uplinks = [ "eth1" ]; } ]; }).config;
      in
      {
        expr = {
          einat = lib.hasInfix "--uplink=eth1" c.systemd.services.sandbox-einat.serviceConfig.ExecCondition;
          uplink = lib.hasInfix "--uplink=eth1" c.systemd.services.sandbox-uplink.serviceConfig.ExecStart;
          udev = lib.hasInfix ''NAME=="eth1"'' c.services.udev.extraRules;
        };
        expected = {
          einat = true;
          uplink = true;
          udev = true;
        };
      };
    # network.nix repeats these constants of internal/uplink
    testUplinkGoConstants =
      let
        go =
          name:
          let
            m = builtins.match ".*\n\t${name} = \"([^\"]+)\"\n.*" (builtins.readFile ../../internal/uplink/uplink.go);
          in
          if m == null then throw "uplink.go has no string constant ${name}" else lib.head m;
      in
      {
        expr = {
          PinDir = (lib.findFirst (m: m.what == "bpffs") { } system.config.systemd.mounts).where or null;
          PrimaryPrefix = system.config.networking.dhcpcd.denyInterfaces;
        };
        expected = {
          PinDir = go "PinDir";
          PrimaryPrefix = [ (go "PrimaryPrefix" + "*") ];
        };
      };
    testHooks =
      let
        hook = lib.getExe pkgs.hello;
        with' = sys: hooks: (sys.extendModules { modules = [ { agent-sandbox.hooks = hooks; } ]; }).config;
        c = with' system {
          start = [
            {
              path = hook;
              capabilities = [ "CAP_NET_ADMIN" ];
            }
            {
              path = hook;
              capabilities = [
                "CAP_BPF"
                "CAP_NET_ADMIN"
              ];
            }
          ];
          stop = [ { path = hook; } ];
        };
        fails =
          hooks: !(builtins.tryEval (builtins.deepSeq (with' system hooks).environment.etc true)).success;
      in
      {
        expr = {
          none =
            system.config.environment.etc ? "agent-sandbox/hooks.json"
            || system.config.security.wrappers ? sandbox-hooks;
          noUser = (with' (nixos { }) { stop = [ { path = hook; } ]; }).security.wrappers ? sandbox-hooks;
          group = system.config.users.groups ? sandbox-hooks;
          noUserGroup = (nixos { }).config.users.groups ? sandbox-hooks;
          config = builtins.fromJSON (
            builtins.unsafeDiscardStringContext c.environment.etc."agent-sandbox/hooks.json".text
          );
          wrapper = {
            inherit (c.security.wrappers.sandbox-hooks)
              source
              capabilities
              owner
              group
              permissions
              ;
          };
          noCaps =
            (with' system { stop = [ { path = hook; } ]; }).security.wrappers.sandbox-hooks.capabilities;
          outside = fails { start = [ { path = "/usr/local/bin/hook"; } ]; };
          unknownCap = fails {
            start = [
              {
                path = hook;
                capabilities = [ "CAP_EVERYTHING" ];
              }
            ];
          };
        };
        expected = {
          none = false;
          noUser = false;
          group = true;
          noUserGroup = false;
          config = {
            start = [
              {
                path = hook;
                capabilities = [ "CAP_NET_ADMIN" ];
              }
              {
                path = hook;
                capabilities = [
                  "CAP_BPF"
                  "CAP_NET_ADMIN"
                ];
              }
            ];
            stop = [
              {
                path = hook;
                capabilities = [ ];
              }
            ];
          };
          wrapper = {
            source = lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.sandbox-hooks;
            capabilities = "cap_net_admin,cap_bpf+ep";
            owner = "root";
            group = "sandbox-hooks";
            permissions = "u+rx,g+xs,o+x";
          };
          noCaps = "";
          outside = true;
          unknownCap = true;
        };
      };
    testLauncherHooks =
      let
        hook = lib.getExe pkgs.hello;
        sys =
          hooks:
          (nixos (lib.recursiveUpdate enabled { permissions.network.hooks.test = hook; })).extendModules {
            modules = [ { agent-sandbox.hooks = hooks; } ];
          };
        of =
          hooks:
          let
            c = (sys hooks).config.home-manager.users.alice.agent-sandbox.claude-desktop;
            roots = l: lib.concatMapStrings (r: r.text or "") l.build.storeRoots;
            pick = sandbox: l: {
              start = lib.hasInfix "'--hooks=" (roots l);
              named = lib.hasInfix ''/sandbox-hooks","name":"${sandbox}"}'' (roots l);
              stop = l.build.launcherConfig.hooks;
              net = lib.hasInfix (builtins.unsafeDiscardStringContext ''"hooks":["${hook}"]'') (roots l);
            };
          in
          {
            default = pick "claude-desktop" c;
            work = pick "claude-desktop-work" c.launchers.work;
          };
      in
      {
        expr = {
          none = of { };
          stop = of { stop = [ { path = hook; } ]; };
          start = of { start = [ { path = hook; } ]; };
        };
        expected =
          let
            both = start: stop: {
              default = {
                inherit start stop;
                named = start;
                net = true;
              };
              work = {
                inherit start stop;
                named = start;
                net = false;
              };
            };
          in
          {
            none = both false false;
            stop = both false true;
            start = both true true;
          };
      };
    testNetworkHooksOrder =
      let
        first = lib.getExe pkgs.hello;
        second = "${pkgs.coreutils}/bin/true";
        c =
          (nixos (
            lib.recursiveUpdate enabled {
              permissions.network.hooks = {
                "20-routes" = second;
                "10-addresses" = first;
              };
            }
          )).config.home-manager.users.alice.agent-sandbox.claude-desktop;
      in
      {
        expr = lib.any (
          r:
          lib.hasInfix (builtins.unsafeDiscardStringContext ''"hooks":["${first}","${second}"]'') (r.text or "")
        ) c.build.storeRoots;
        expected = true;
      };
    testNetworkd = {
      expr = {
        networkd =
          let
            n =
              (system.extendModules { modules = [ { systemd.network.enable = true; } ]; })
              .config.systemd.network.networks."10-sandbox-primaries";
          in
          {
            inherit (n.matchConfig) Name;
            inherit (n.linkConfig) Unmanaged;
          };
        off = system.config.systemd.network.networks ? "10-sandbox-primaries";
      };
      expected = {
        networkd = {
          Name = "sbx-*";
          Unmanaged = true;
        };
        off = false;
      };
    };
    testKernelAssertion = {
      expr = map (a: a.message) (
        lib.filter (a: !a.assertion)
          (system.extendModules { modules = [ { boot.kernelPackages = pkgs.linuxPackages_6_6; } ]; })
          .config.assertions
      );
      expected = [
        "agent-sandbox: the sandbox network needs Linux 6.8 or later, this machine has ${pkgs.linuxPackages_6_6.kernel.version}."
      ];
    };
    testGraphicsAssertion =
      let
        without =
          cfg:
          map (a: a.message) (
            failedAssertions (
              (nixos cfg).extendModules { modules = [ { hardware.graphics.enable = lib.mkForce false; } ]; }
            )
          );
        message = "agent-sandbox.claude-desktop: the gpu feature uses the host's graphics drivers, but hardware.graphics.enable is off on this machine. Enable it there if this is a desktop; the module doesn't, so it never pulls a graphics stack onto a server.";
      in
      {
        expr = {
          default = without enabled;
          work = without (
            lib.recursiveUpdate enabled {
              features.gpu.enable = false;
              launchers.work.features.gpu.enable = true;
            }
          );
          none = without (lib.recursiveUpdate enabled { features.gpu.enable = false; });
        };
        expected = {
          default = [ message ];
          work = [ message ];
          none = [ ];
        };
      };
    testCudaAssertion =
      let
        failed = cfg: map (a: a.message) (failedAssertions (nixos (lib.recursiveUpdate enabled cfg)));
        message =
          launcher:
          "agent-sandbox.claude-desktop: ${launcher}features.cuda: needs features.gpu, which brings the drivers and NVIDIA's nodes CUDA opens";
      in
      {
        expr = {
          alone = failed {
            features.gpu.enable = false;
            features.cuda.enable = true;
          };
          work = failed { launchers.work.features.cuda.enable = true; };
          withGpu = failed { features.cuda.enable = true; };
          off = failed { features.gpu.enable = false; };
        };
        expected = {
          alone = [ (message "") ];
          work = [ (message "launchers.work.") ];
          withGpu = [ ];
          off = [ ];
        };
      };
    testUsersGroupAssertion = {
      expr = map (a: a.message) (lib.filter (a: !a.assertion) ownGroup.config.assertions);
      expected = [
        "agent-sandbox: alice enables a sandbox but isn't in group users, which netns-netkit is limited to. Add users to users.users.alice.extraGroups."
      ];
    };
    testSubIdsAssertion = {
      expr = map (a: a.message) (
        lib.filter (a: !a.assertion)
          (system.extendModules {
            modules = [ { users.users.alice.autoSubUidGidRange = lib.mkForce false; } ];
          }).config.assertions
      );
      expected = [
        "agent-sandbox: alice enables a sandbox but has no subordinate uid and gid range, which the sandbox maps into its user namespace. Set users.users.alice.autoSubUidGidRange, or subUidRanges and subGidRanges."
      ];
    };
    # The module mkForces it, so only a higher priority gets past it.
    testNetnsAssertionNetwork = {
      expr = lib.length (
        failedAssertions (nixos (enabled // { sandbox.bubblewrap.network = lib.mkOverride 10 true; }))
      );
      expected = 1;
    };
    testNameserversAssertion = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            enabled
            // {
              nameservers = [
                "192.168.1.1"
                "fd00::53"
              ];
              launchers.work.nameservers = [
                "9.9.9.9"
                "256.1.1.1"
                "10.0.0.1\nsearch evil"
                "fd00::/64"
              ];
            }
          )
        )
      );
      expected = [
        ''agent-sandbox.claude-desktop: launchers.work.nameservers must be IP addresses: "9.9.9.9", "256.1.1.1", "10.0.0.1\nsearch evil", "fd00::/64"''
      ];
    };
    testNetworkOff =
      let
        sys = nixos (
          lib.recursiveUpdate enabled {
            launchers.work.permissions.network = {
              enable = false;
              hooks.test = lib.getExe pkgs.hello;
            };
          }
        );
        c = sys.config.home-manager.users.alice.agent-sandbox.claude-desktop;
        of = l: {
          net = lib.any (r: lib.hasInfix "'--net=" (r.text or "")) l.build.storeRoots;
          netHooks = lib.any (r: lib.hasInfix "'--net-hooks=" (r.text or "")) l.build.storeRoots;
          inherit (l.build.launcherConfig) network;
        };
      in
      {
        expr = {
          default = of c;
          work = of c.launchers.work;
          failed = failedAssertions sys;
        };
        expected = {
          default = {
            net = true;
            netHooks = false;
            network = true;
          };
          work = {
            net = false;
            netHooks = true;
            network = false;
          };
          failed = [ ];
        };
      };
    testHostOnly = {
      expr =
        let
          sys = nixos (
            lib.recursiveUpdate enabled {
              launchers.work.permissions = {
                network.uplink.enable = false;
                broker.enable = true;
                grants.web = {
                  capability = "port";
                  params = {
                    protocol = "tcp";
                    port = 8080;
                  };
                };
              };
            }
          );
          l = sys.config.home-manager.users.alice.agent-sandbox.claude-desktop.launchers.work;
        in
        {
          inherit (l.build.launcherConfig) network hostOnly;
          inherit (l.permissions.network) mdns;
          failed = failedAssertions sys;
        };
      expected = {
        network = true;
        hostOnly = true;
        mdns = false;
        failed = [ ];
      };
    };
    testNetworkOffPortGrant = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              launchers.work.permissions = {
                network.enable = false;
                broker.enable = true;
                grants.web = {
                  capability = "port";
                  params = {
                    protocol = "tcp";
                    port = 8080;
                  };
                };
              };
            }
          )
        )
      );
      expected = [
        "agent-sandbox.claude-desktop: launchers.work.permissions.grants.web: no port grants with permissions.network.enable off, the sandbox has no network"
      ];
    };
    testExtraPath = {
      expr = lib.head (
        lib.splitString ":" alice.agent-sandbox.claude-desktop.mcpServers.claude-code.env.PATH
      );
      expected = "/srv/bin";
    };
    testLaunchers = {
      expr = map (p: p.name) (lib.filter (p: lib.hasPrefix "claude-desktop" p.name) alice.home.packages);
      expected = [
        "claude-desktop-sandboxed"
        "claude-desktop-work-sandboxed"
      ];
    };
    # A read-only bind holds files of the host, which the state script leaves alone.
    testReadOnlyHomeBind = {
      expr =
        map
          (
            rw:
            (nixos (enabled // { permissions.mounts."/home/alice/.config/Claude".rw = lib.mkForce rw; }))
            .config.home-manager.users.alice.agent-sandbox.claude-desktop.build.launcherConfig.homeDirs
          )
          [
            false
            true
          ];
      expected = [
        [
          "/home/alice/.local/share/agent-sandbox/claude-desktop/home"
          "/home/alice/.claude"
        ]
        [
          "/home/alice/.local/share/agent-sandbox/claude-desktop/home"
          "/home/alice/.claude"
          "/home/alice/.config/Claude"
        ]
      ];
    };
    # S14
    testStateBinds = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              permissions.mounts."/srv/local".src = "/home/alice/.local/";
              permissions.mounts."/srv/run".src = "/run/user/1000";
              permissions.mounts."/srv/sock".src = "/run/user/1000/agent-sandbox/claude-desktop-permissions-control.sock";
              # Any other socket in the runtime dir is the call of the user.
              permissions.mounts."/srv/agent".src = "/run/user/1000/ssh-agent.sock";
              launchers.work.permissions.mounts."/srv/other".src = "/home/alice/.local/share/agent-sandbox/claude-desktop/home";
              launchers.work.permissions.mounts."/srv/store".src =
                "/home/alice/.local/share/agent-sandbox/claude-desktop-work/nix-store.id";
              launchers.work.permissions.mounts."/srv/root".src = "/home/alice/.local/share/agent-sandbox";
              launchers.work.permissions.mounts."/srv/pad".src =
                "/home/alice/.local/share/agent-sandbox/claude-desktop/scratch";
            }
          )
        )
      );
      expected =
        map
          (
            b:
            "agent-sandbox.claude-desktop: ${b}, which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or agent-sandbox dir; no sandbox may reach those"
          )
          [
            ''permissions.mounts."/srv/local" binds /home/alice/.local/''
            ''permissions.mounts."/srv/run" binds /run/user/1000''
            ''permissions.mounts."/srv/sock" binds /run/user/1000/agent-sandbox/claude-desktop-permissions-control.sock''
            ''launchers.work.permissions.mounts."/srv/other" binds /home/alice/.local/share/agent-sandbox/claude-desktop/home''
            ''launchers.work.permissions.mounts."/srv/pad" binds /home/alice/.local/share/agent-sandbox/claude-desktop/scratch''
            ''launchers.work.permissions.mounts."/srv/root" binds /home/alice/.local/share/agent-sandbox''
          ];
    };
    # S14: a launcher's own state dir is its to bind, whole or in part; another's and the root holding them aren't
    testOwnStateDir =
      let
        sys = withStandInCfg { } {
          agent-sandbox.stand-in = {
            permissions.mounts."/srv/state" = {
              src = "/home/alice/.local/share/agent-sandbox/stand-in";
              rw = true;
            };
            permissions.mounts."/tmp/x-{uid}" = {
              src = "/home/alice/.local/share/agent-sandbox/stand-in/tmp-x";
              rw = true;
              missing = "create";
            };
            permissions.mounts."/srv/maybe" = {
              src = "/srv/maybe";
              missing = "skip";
            };
            launchers.work.permissions.mounts."/srv/x".src = "/home/alice/.local/share/agent-sandbox/stand-in/tmp-x";
          };
        };
        si = sys.config.home-manager.users.alice.agent-sandbox.stand-in;
        pick = paths: lib.filter (b: lib.elem b.src paths);
      in
      {
        expr = {
          failed = map (a: a.message) (failedAssertions sys);
          binds = pick [
            "/home/alice/.local/share/agent-sandbox/stand-in/tmp-x"
            "/srv/maybe"
            "/home/alice/.local/share/agent-sandbox/stand-in"
          ] si.build.launcherConfig.binds;
          overview = lib.filter (b: b.path == "/tmp/x-<uid>" || b.path == "/srv/maybe") si.build.permissionsConfig.overview.mounts;
        };
        expected = {
          failed =
            # The launcher writes the identity files there, the state script works in the home, bwrap binds /nix
            lib.mapAttrsToList
              (
                m: src:
                "agent-sandbox.stand-in: permissions.mounts.\"${m}\" binds /home/alice/.local/share/agent-sandbox/stand-in/${src}, which lies beneath /home/alice/.local/share/agent-sandbox/stand-in, a directory the sandbox writes: it can put a link in its place, which the next launch would follow to anything you reach. Bind it from somewhere the sandbox can't write, or leave it to the bind that holds it"
              )
              {
                "/etc/group" = "etc/group";
                "/etc/machine-id" = "etc/machine-id";
                "/etc/passwd" = "etc/passwd";
                "/home/alice" = "home";
                "/nix" = "nix";
              }
            ++ [
              "agent-sandbox.stand-in: launchers.work.permissions.mounts.\"/srv/x\" binds /home/alice/.local/share/agent-sandbox/stand-in/tmp-x, which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or agent-sandbox dir; no sandbox may reach those"
            ];
          binds = [
            {
              src = "/srv/maybe";
              missing = "skip";
            }
            { src = "/home/alice/.local/share/agent-sandbox/stand-in"; }
            {
              src = "/home/alice/.local/share/agent-sandbox/stand-in/tmp-x";
              missing = "create";
            }
          ];
          overview = [
            {
              path = "/srv/maybe";
              type = "bind";
              src = "/srv/maybe";
              rw = false;
              optional = true;
            }
            {
              path = "/tmp/x-<uid>";
              type = "bind";
              src = "/home/alice/.local/share/agent-sandbox/stand-in/tmp-x";
              rw = true;
              optional = false;
            }
          ];
        };
      };
    # The core's /sys and /tmp give way to a config's entry. A tmpfs or a sysfs has no source: neither the checks on a
    # source nor the launcher's look at one reaches it
    testMountTypes =
      let
        overridden = {
          permissions.mounts = {
            "/sys".type = "bind";
            "/tmp".rw = false;
            "/run/user/1000/x".type = "tmpfs";
            "/proc/x".type = "sysfs";
          };
        };
        sys = nixos (lib.recursiveUpdate enabled overridden);
        cd = sys.config.home-manager.users.alice.agent-sandbox.claude-desktop;
        of = l: {
          types = lib.mapAttrs (_: m: { inherit (m) type rw; }) (
            lib.getAttrs [ "/sys" "/tmp" ] l.permissions.mounts
          );
          binds = lib.filter (
            b:
            lib.elem b.src [
              "/sys"
              "/tmp"
              "/run/user/1000/x"
              "/proc/x"
            ]
          ) l.build.launcherConfig.binds;
          overview = lib.filter (
            m:
            lib.elem m.path [
              "/sys"
              "/tmp"
            ]
          ) l.build.permissionsConfig.overview.mounts;
        };
      in
      {
        expr = {
          default = of alice.agent-sandbox.claude-desktop;
          overridden = of cd;
          failed = map (a: a.message) (failedAssertions sys);
        };
        expected = {
          default = {
            types = {
              "/sys" = {
                type = "sysfs";
                rw = false;
              };
              "/tmp" = {
                type = "tmpfs";
                rw = true;
              };
            };
            binds = [ ];
            overview = [
              {
                path = "/sys";
                type = "sysfs";
                rw = false;
                optional = false;
              }
              {
                path = "/tmp";
                type = "tmpfs";
                rw = true;
                optional = false;
              }
            ];
          };
          overridden = {
            types = {
              "/sys" = {
                type = "bind";
                rw = false;
              };
              "/tmp" = {
                type = "tmpfs";
                rw = false;
              };
            };
            binds = [ { src = "/sys"; } ];
            overview = [
              {
                path = "/sys";
                type = "bind";
                src = "/sys";
                rw = false;
                optional = false;
              }
              {
                path = "/tmp";
                type = "tmpfs";
                rw = false;
                optional = false;
              }
            ];
          };
          failed = [ ];
        };
      };
    # The identity files are core mounts a config overrides by path. The launcher writes the state dir ones, and leaves
    # the host file at its own path alone
    testIdentityMounts =
      let
        paths = [
          "/etc/group"
          "/etc/hostname"
          "/etc/hosts"
          "/etc/machine-id"
          "/etc/passwd"
        ];
        name = src: if lib.hasPrefix "${builtins.storeDir}/" src then lib.substring 33 (-1) (baseNameOf src) else src;
        of = l: {
          srcs = lib.mapAttrs (_: m: {
            inherit (m) type rw;
            src = name m.src;
          }) (lib.getAttrs paths l.permissions.mounts);
          inherit (l.build.launcherConfig) identity shell;
          core = lib.filter (p: lib.elem p paths) l.build.coreMounts;
        };
        sys = nixos (
          lib.recursiveUpdate enabled {
            permissions.mounts."/etc/passwd".src = "/etc/passwd";
          }
        );
        cd = sys.config.home-manager.users.alice.agent-sandbox.claude-desktop;
        state = "/home/alice/.local/share/agent-sandbox/claude-desktop";
        bind = src: {
          type = "bind";
          rw = false;
          inherit src;
        };
      in
      {
        expr = {
          default = of alice.agent-sandbox.claude-desktop;
          passwd = (of cd).srcs."/etc/passwd";
          written = lib.attrNames cd.build.launcherConfig.identity;
          work = { inherit ((of cd.launchers.work).srcs) "/etc/hosts" "/etc/machine-id"; };
          failed = map (a: a.message) (failedAssertions sys);
        };
        expected = {
          default = {
            srcs = {
              "/etc/group" = bind "${state}/etc/group";
              "/etc/hostname" = bind "claude-desktop-hostname";
              "/etc/hosts" = bind "claude-desktop-hosts";
              "/etc/machine-id" = bind "${state}/etc/machine-id";
              "/etc/passwd" = bind "${state}/etc/passwd";
            };
            identity = {
              group = "${state}/etc/group";
              machine-id = "${state}/etc/machine-id";
              passwd = "${state}/etc/passwd";
            };
            shell = "/run/current-system/sw/bin/bash";
            core = paths;
          };
          passwd = bind "/etc/passwd";
          written = [
            "group"
            "machine-id"
          ];
          work = {
            "/etc/hosts" = bind "claude-desktop-work-hosts";
            "/etc/machine-id" = bind "${state}-work/etc/machine-id";
          };
          failed = [ ];
        };
      };
    # The store follows the source of /nix unless a config moves it too; the sources go through the refusal rule as
    # any other
    testStoreMounts =
      let
        of = l: {
          srcs = map (p: l.permissions.mounts.${p}.src) [
            "/nix"
            "/nix/store"
          ];
          inherit (l.build.launcherConfig) nixDir storeDir;
        };
        sys = nixos (
          lib.recursiveUpdate enabled {
            permissions.mounts."/nix".src = "/mnt/disk/nix";
            launchers.work.permissions.mounts = {
              "/nix".src = "/mnt/disk/work-nix";
              "/nix/store".src = "/mnt/fast/work-store";
            };
          }
        );
        cd = sys.config.home-manager.users.alice.agent-sandbox.claude-desktop;
        other = "/home/alice/.local/share/agent-sandbox/claude-desktop/nix";
        refusing = nixos (lib.recursiveUpdate enabled { launchers.work.permissions.mounts."/nix".src = other; });
        state = "/home/alice/.local/share/agent-sandbox/claude-desktop";
      in
      {
        expr = {
          default = of alice.agent-sandbox.claude-desktop;
          nix = of cd;
          both = of cd.launchers.work;
          failed = map (a: a.message) (failedAssertions sys);
          refused = map (a: a.message) (failedAssertions refusing);
        };
        expected = {
          default = {
            srcs = [
              "${state}/nix"
              "${state}/nix/store"
            ];
            nixDir = "${state}/nix";
            storeDir = "${state}/nix/store";
          };
          nix = {
            srcs = [
              "/mnt/disk/nix"
              "/mnt/disk/nix/store"
            ];
            nixDir = "/mnt/disk/nix";
            storeDir = "/mnt/disk/nix/store";
          };
          both = {
            srcs = [
              "/mnt/disk/work-nix"
              "/mnt/fast/work-store"
            ];
            nixDir = "/mnt/disk/work-nix";
            storeDir = "/mnt/fast/work-store";
          };
          failed = [ ];
          refused =
            map
              (
                b:
                "agent-sandbox.claude-desktop: launchers.work.permissions.mounts.${b}, which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or agent-sandbox dir; no sandbox may reach those"
              )
              [
                ''"/nix" binds ${other}''
                ''"/nix/store" binds ${other}/store''
              ];
        };
      };
    # A launcher with its home, identity files and store in one folder of its own: the launcher and the state script
    # follow the sources; a host file at its own path and a store file aren't written; a source the
    # launcher or the state script works in beneath a read-write bind fails the nesting guard
    testMovedState =
      let
        dir = "/srv/sandbox";
        group = pkgs.writeText "group" "";
        sys = nixos (
          lib.recursiveUpdate enabled {
            permissions.mounts = {
              "/etc/passwd".src = "/etc/passwd/";
              "/etc/group".src = "${group}";
            };
            launchers.work.permissions.mounts = {
              "/home/alice".src = "${dir}/home/";
              "/etc/machine-id".src = "${dir}/etc/machine-id";
              "/etc/passwd".src = "${dir}/etc/passwd";
              "/etc/group".src = "${dir}/etc/group";
              "/nix".src = "${dir}/nix";
            };
          }
        );
        cd = sys.config.home-manager.users.alice.agent-sandbox.claude-desktop;
        w = cd.launchers.work;
        nested = nixos (
          lib.recursiveUpdate enabled {
            launchers.work.permissions.mounts = {
              "/home/alice".src = "${dir}/home";
              "/etc/passwd".src = "${dir}/home/.etc/passwd";
              "/etc/machine-id".src = "${dir}/etc/machine-id";
              "/srv/etc" = {
                src = "${dir}/etc";
                rw = true;
              };
              "/srv/all" = {
                src = dir;
                rw = true;
              };
            };
          }
        );
        state = "/home/alice/.local/share/agent-sandbox/claude-desktop";
      in
      {
        expr = {
          launcher = {
            inherit (w.build.launcherConfig)
              home
              identity
              nixDir
              storeDir
              homeDirs
              ;
          };
          vars = {
            inherit (w.build.stateVars)
              SANDBOX_HOME
              RESOLV_CONF
              NIX_DIR
              STORE_DIR
              DOT_CLAUDE
              CONFIG
              ;
          };
          mounts = lib.mapAttrs (_: m: m.src) (
            lib.getAttrs [
              "/home/alice"
              "/etc/machine-id"
              "/etc/passwd"
              "/etc/group"
            ] w.permissions.mounts
          );
          kept = cd.build.launcherConfig.identity;
          failed = map (a: a.message) (failedAssertions sys);
          nested = map (a: a.message) (failedAssertions nested);
        };
        expected = {
          launcher = {
            home = "${dir}/home";
            identity = {
              machine-id = "${dir}/etc/machine-id";
              passwd = "${dir}/etc/passwd";
              group = "${dir}/etc/group";
            };
            nixDir = "${dir}/nix";
            storeDir = "${dir}/nix/store";
            homeDirs = [ "${dir}/home" ];
          };
          vars = {
            SANDBOX_HOME = "${dir}/home";
            RESOLV_CONF = "${dir}/home/.config/resolv.conf";
            NIX_DIR = "${dir}/nix";
            STORE_DIR = "${dir}/nix/store";
            DOT_CLAUDE = "${dir}/home/.claude";
            CONFIG = "${dir}/home/.config/Claude/claude_desktop_config.json";
          };
          mounts = {
            "/home/alice" = "${dir}/home/";
            "/etc/machine-id" = "${dir}/etc/machine-id";
            "/etc/passwd" = "${dir}/etc/passwd";
            "/etc/group" = "${dir}/etc/group";
          };
          kept = {
            machine-id = "${state}/etc/machine-id";
          };
          failed = [ ];
          nested =
            map
              (
                b:
                "agent-sandbox.claude-desktop: launchers.work.permissions.mounts.${b}, a directory the sandbox writes: it can put a link in its place, which the next launch would follow to anything you reach. Bind it from somewhere the sandbox can't write, or leave it to the bind that holds it"
              )
              [
                ''"/etc/machine-id" binds ${dir}/etc/machine-id, which lies beneath ${dir}''
                ''"/etc/passwd" binds ${dir}/home/.etc/passwd, which lies beneath ${dir}/home''
                ''"/home/alice" binds ${dir}/home, which lies beneath ${dir}''
              ];
        };
      };
    # nixpak binds nothing of the /etc of the host into M1, whose /etc the FHS env shows at /.host-etc
    testNoHostEtc =
      let
        of =
          l:
          let
            nixpak = l.build.sandboxed.config;
            bwrap = nixpak.bubblewrap;
          in
          {
            sources = lib.filter (s: lib.isString s && lib.hasPrefix "/etc/" s) (
              map (b: if lib.isList b then lib.head b else b) (bwrap.bind.ro ++ bwrap.bind.rw ++ bwrap.bind.dev)
            );
            shared = nixpak.flatpak.sharedNamespaces;
          };
        none = {
          sources = [ ];
          shared = [ "network" ];
        };
      in
      {
        expr = {
          default = of alice.agent-sandbox.claude-desktop;
          work = of alice.agent-sandbox.claude-desktop.launchers.work;
        };
        expected = {
          default = none;
          work = none;
        };
      };
    # The name and home of the user in the sandbox: the host ones by default, values a launcher sets otherwise, which
    # the account, USER, HOME, the mount of the home, the start directory and the paths the app keeps in it follow
    testUserIdentity =
      let
        sys = nixos (
          lib.recursiveUpdate enabled {
            user = {
              name = "user";
              home = "/home/user";
            };
            launchers.odd.user.name = "a$b\"c`d\\";
            launchers.bad.user.home = "/home/user/";
          }
        );
        cd = sys.config.home-manager.users.alice.agent-sandbox.claude-desktop;
        state = "/home/alice/.local/share/agent-sandbox/claude-desktop";
        of = l: {
          inherit (l.build.launcherConfig) user;
          env = lib.mapAttrs (_: v: v.value) { inherit (l.env) HOME USER; };
          home = { inherit (l.permissions.mounts.${l.user.home}) type src rw; };
          core = lib.elem l.user.home l.build.coreMounts;
          chdir = lib.elem "--chdir ${l.user.home}" (l.build.fhsEnvArgs { }).extraBwrapArgs;
          resolvConf = lib.hasInfix "ln -s ${l.user.home}/.config/resolv.conf $out/etc/resolv.conf" (
            l.build.fhsEnvArgs { }
          ).extraBuildCommands;
          doc = lib.hasInfix "- `${l.user.home}` (rw, from `${l.build.launcherConfig.sandbox}/home` in the state root)\n" (
            l.build.environment.generated
          );
        };
      in
      {
        expr = {
          default = of cd;
          work = of cd.launchers.work;
          odd = (of cd.launchers.odd).env.USER;
          kept = lib.mapAttrs (_: m: m.src) (
            lib.filterAttrs (p: _: lib.hasPrefix "/home/user/." p) cd.permissions.mounts
          );
          dotClaude = cd.build.stateVars.DOT_CLAUDE;
          failed = map (a: a.message) (failedAssertions sys);
        };
        expected = {
          default = {
            user = {
              name = "user";
              home = "/home/user";
            };
            env = {
              HOME = "/home/user";
              USER = "user";
            };
            home = {
              type = "bind";
              src = "${state}/home";
              rw = true;
            };
            core = true;
            chdir = true;
            resolvConf = true;
            doc = true;
          };
          work = {
            user = {
              name = "alice";
              home = "/home/alice";
            };
            env = {
              HOME = "/home/alice";
              USER = "alice";
            };
            home = {
              type = "bind";
              src = "${state}-work/home";
              rw = true;
            };
            core = true;
            chdir = true;
            resolvConf = true;
            doc = true;
          };
          odd = "a\\$b\\\"c\\`d\\\\";
          kept = {
            "/home/user/.claude" = "/home/alice/.claude";
            "/home/user/.config/Claude" = "/home/alice/.config/Claude";
          };
          dotClaude = "/home/alice/.claude";
          failed = [
            "agent-sandbox.claude-desktop: launchers.bad.user.home is /home/user/, which isn't a clean absolute path below / (no ., .. or empty segments, no trailing slash)"
          ];
        };
      };
    # host binds the sockets of the namespace on the host; sandbox and volatile ship the units of a journald, its
    # storage, no rate limit and its size drop-in, sandbox with journal/ of the state dir mounted. Only host has a
    # namespace on the host for what the sandbox writes
    testJournalModes =
      let
        sys = nixos (
          enabled
          // {
            launchers.box.permissions.journal = "sandbox";
            launchers.ram = {
              permissions.journal = "volatile";
              # A config replaces the size drop-in by its path
              files."/etc/systemd/journald.conf.d/size.conf".text = "[Journal]\nRuntimeMaxUse=4M\n";
            };
          }
        );
        cd = sys.config.home-manager.users.alice.agent-sandbox.claude-desktop;
        state = "/home/alice/.local/share/agent-sandbox/claude-desktop";
        of =
          l:
          let
            bwrap = l.build.sandboxed.config.bubblewrap;
            dests = map (b: if lib.isList b then lib.elemAt b 1 else b);
          in
          {
            inherit (l.build.launcherConfig) sandboxJournal;
            mount = lib.mapAttrs (_: m: { inherit (m) src rw missing; }) (
              lib.filterAttrs (p: _: p == "/var/log/journal") l.permissions.mounts
            );
            core = lib.elem "/var/log/journal" l.build.coreMounts;
            units = lib.filter (lib.hasInfix "journald") (lib.attrNames l.build.userUnits);
            sockets = lib.filter (d: lib.isString d && lib.hasPrefix "/run/systemd/journal" d) (dests bwrap.bind.ro);
            devLog = lib.elem "/dev/log" (dests bwrap.bind.dev);
            conf = lib.mapAttrs (_: f: f.text) (
              lib.filterAttrs (p: f: f.enable && lib.hasPrefix "/etc/systemd/journald.conf" p) l.files
            );
            flush = lib.hasInfix "ExecStartPost=" (l.build.userUnits."claude-desktop-journald.service" or "");
          };
        size = ''
          [Journal]
          SystemMaxUse=512M
          RuntimeMaxUse=64M
        '';
      in
      {
        expr = {
          failed = map (a: a.message) (failedAssertions sys);
          default = of cd;
          box = of cd.launchers.box;
          ram = of cd.launchers.ram;
          namespaces = lib.filter (lib.hasInfix "claude-desktop") sys.config.systemd.targets.sockets.wants;
        };
        expected = {
          failed = [ ];
          default = {
            sandboxJournal = "claude-desktop_sandbox";
            mount = { };
            core = false;
            units = [ ];
            sockets = [
              "/run/systemd/journal/socket"
              "/run/systemd/journal/stdout"
            ];
            devLog = true;
            conf = { };
            flush = false;
          };
          box = {
            sandboxJournal = null;
            mount."/var/log/journal" = {
              src = "${state}-box/journal";
              rw = true;
              missing = "create";
            };
            core = true;
            units = [
              "claude-desktop-journald-dev-log.socket"
              "claude-desktop-journald.service"
              "claude-desktop-journald.socket"
            ];
            sockets = [ ];
            devLog = false;
            conf = {
              "/etc/systemd/journald.conf" = "[Journal]\nStorage=persistent\nRateLimitIntervalSec=0\n";
              "/etc/systemd/journald.conf.d/size.conf" = size;
            };
            flush = true;
          };
          ram = {
            sandboxJournal = null;
            mount = { };
            core = false;
            units = [
              "claude-desktop-journald-dev-log.socket"
              "claude-desktop-journald.service"
              "claude-desktop-journald.socket"
            ];
            sockets = [ ];
            devLog = false;
            conf = {
              "/etc/systemd/journald.conf" = "[Journal]\nStorage=volatile\nRateLimitIntervalSec=0\n";
              "/etc/systemd/journald.conf.d/size.conf" = "[Journal]\nRuntimeMaxUse=4M\n";
            };
            flush = false;
          };
          namespaces = [
            "systemd-journald@claude-desktop.socket"
            "systemd-journald@claude-desktop_sandbox.socket"
            "systemd-journald@claude-desktop-box.socket"
            "systemd-journald@claude-desktop-ram.socket"
          ];
        };
      };
    testUnitsOwnNames = {
      expr = map (a: a.message) (
        failedAssertions (nixos (enabled // { units."claude-desktop-store-gc.timer" = "[Timer]"; }))
      );
      expected = [
        "agent-sandbox.claude-desktop: units starting with claude-desktop- are the module's own: claude-desktop-store-gc.timer"
      ];
    };
    testTimerFrequencies =
      let
        c =
          (nixos (
            lib.recursiveUpdate enabled {
              storeGc.frequency = "Mon *-*-* 04:00";
              launchers.work.storeGc.frequency = null;
            }
          )).config.home-manager.users.alice.agent-sandbox.claude-desktop;
        of = l: lib.filterAttrs (n: _: lib.hasPrefix "claude-desktop-" n) l.build.userUnits;
        timer = spec: "[Timer]\nOnCalendar=${spec}\nPersistent=true\n";
      in
      {
        expr = {
          default = lib.mapAttrs (n: v: if lib.hasSuffix ".timer" n then v else true) (of c);
          work = lib.mapAttrs (n: v: if lib.hasSuffix ".timer" n then v else true) (of c.launchers.work);
          twoLines =
            (builtins.tryEval (
              builtins.deepSeq
                (nixos (enabled // { storeGc.frequency = "weekly\nOnCalendar=minutely"; }))
                .config.home-manager.users.alice.agent-sandbox.claude-desktop.build.userUnits
                true
            )).success;
        };
        expected = {
          default = {
            "claude-desktop-store-gc.service" = true;
            "claude-desktop-store-gc.path" = true;
            "claude-desktop-store-gc.timer" = timer "Mon *-*-* 04:00";
          };
          work = {
            "claude-desktop-store-gc.service" = true;
            "claude-desktop-store-gc.path" = true;
          };
          twoLines = false;
        };
      };
    testLauncherName = {
      expr = map (a: a.message) (failedAssertions (nixos (enabled // { launchers.Work = { }; })));
      expected = [ "agent-sandbox.claude-desktop: launcher name Work must match [a-z][a-z0-9-]*" ];
    };
    testLauncherNameMax = {
      expr = failedAssertions (
        nixos (enabled // { launchers.${lib.fixedWidthString launcherNameMax "a" "w"} = { }; })
      );
      expected = [ ];
    };
    testLauncherNameTooLong =
      let
        name = lib.fixedWidthString (launcherNameMax + 1) "a" "w";
      in
      {
        expr = map (a: a.message) (failedAssertions (nixos (enabled // { launchers.${name} = { }; })));
        expected = [
          "agent-sandbox.claude-desktop: launcher name ${name} must be at most ${toString launcherNameMax} characters, so the socket paths its sandbox's name claude-desktop-<name> goes into fit a socket's 107 bytes and its NUL; the longest is the broker's, /run/user/<uid>/agent-sandbox/claude-desktop-<name>-permissions/request.sock"
        ];
      };
    # 4294967294, the largest valid uid, gives the longest runtime dir.
    testLauncherNameSockets =
      let
        name = lib.fixedWidthString launcherNameMax "a" "w";
        sys = nixos (enabled // { launchers.${name}.permissions.broker.enable = true; });
        cfg =
          sys.config.home-manager.users.alice.agent-sandbox.claude-desktop.launchers.${name}.build.launcherConfig;
        runtime = "/run/user/4294967294/agent-sandbox";
        journals = lib.filter (lib.hasInfix name) sys.config.systemd.targets.sockets.wants;
      in
      {
        expr = {
          failed = failedAssertions sys;
          sockets = lib.sort (a: b: a > b) (
            map lib.stringLength (
              [
                "${runtime}/claude-desktop-${name}-app.service.warn"
                "${runtime}/${cfg.permissions.dir}-control.sock"
                "${runtime}/${cfg.permissions.dir}/request.sock"
              ]
              ++ map (
                j:
                "/run/systemd/journal.${lib.removePrefix "systemd-journald@" (lib.removeSuffix ".socket" j)}/io.systemd.journal"
              ) journals
            )
          );
        };
        expected = {
          failed = [ ];
          sockets = [
            107
            107
            99
            95
            87
          ];
        };
      };
    testSandboxNameMaxAgrees = {
      expr = {
        module = (import ../home/sandbox/lib.nix {
          inherit pkgs lib;
          inputs = { self.packages = { }; };
          hm = { };
          hmOptions = { };
          osConfig = { };
          app.name = "x";
        }).sandboxNameMax;
        warn = lib.toInt (
          builtins.head (
            builtins.match ".*\nconst sandboxNameMax = ([0-9]+)\n.*" (
              builtins.readFile ../../cmd/launcher/warn_test.go
            )
          )
        );
        helpers = builtins.match ".*\nvar SandboxName = [^\n]*a-z0-9-][{]0,([0-9]+)[}][^\n]*\n.*" (
          builtins.readFile ../../internal/caller/caller.go
        );
      };
      expected = {
        module = sandboxNameMax;
        warn = sandboxNameMax;
        helpers = [ (toString (sandboxNameMax - 1)) ];
      };
    };
    testSecondApp =
      let
        sys = withStandIn "stand-in";
        hm = sys.config.home-manager.users.alice.agent-sandbox;
        configs = lib.concatMap (a: [
          hm.${a}.build.launcherConfig
          hm.${a}.launchers.work.build.launcherConfig
        ]) [
          "claude-desktop"
          "stand-in"
        ];
        fields = [
          "sandbox"
          "stateDir"
          "home"
          "unit"
          "slice"
          "journal"
          "sandboxJournal"
          "appId"
          "appPid"
          "storeRootsLink"
        ];
        # rs is 1000, the uid of alice, in base 36.
        primary = name: "sbx-rs-${builtins.substring 0 8 (builtins.hashString "sha256" name)}";
        netName =
          l:
          let
            roots = lib.concatMapStrings (r: r.text or "") l.build.storeRoots;
          in
          lib.hasInfix ''"name":"${l.build.launcherConfig.sandbox}","netnsNetkit":'' roots;
      in
      {
        expr = {
          failed = map (a: a.message) (failedAssertions sys);
          sandboxes = map (c: c.sandbox) configs;
          unique = lib.genAttrs fields (f: lib.allUnique (map (c: c.${f}) configs));
          journals = lib.filter (lib.hasInfix "stand-in") sys.config.systemd.targets.sockets.wants;
          primaries = lib.allUnique (map (c: primary c.sandbox) configs);
          netNames = map netName [
            hm.claude-desktop
            hm.stand-in
          ];
          standInDefault = {
            inherit (lib.head (lib.drop 2 configs)) appId app sandbox unit;
          };
        };
        expected = {
          failed = [ ];
          sandboxes = [
            "claude-desktop"
            "claude-desktop-work"
            "stand-in"
            "stand-in-work"
          ];
          unique = lib.genAttrs fields (_: true);
          journals = [
            "systemd-journald@stand-in.socket"
            "systemd-journald@stand-in_sandbox.socket"
            "systemd-journald@stand-in-work.socket"
            "systemd-journald@stand-in-work_sandbox.socket"
          ];
          primaries = true;
          netNames = [
            true
            true
          ];
          standInDefault = {
            appId = "org.example.StandIn";
            app = "Stand-in";
            sandbox = "stand-in";
            unit = "stand-in-app.service";
          };
        };
      };
    testPaseo =
      let
        hm = paseoSystem.config.home-manager.users.alice.agent-sandbox;
        configs = lib.concatMap (a: [
          hm.${a}.build.launcherConfig
          hm.${a}.launchers.work.build.launcherConfig
        ]) [
          "claude-desktop"
          "paseo"
        ];
        pick = c: {
          inherit (c)
            sandbox
            appId
            app
            appArgs
            unit
            stateDir
            homeDirs
            ;
        };
      in
      {
        expr = {
          failed = map (a: a.message) (failedAssertions paseoSystem);
          unique = lib.genAttrs [ "sandbox" "appId" "stateDir" "home" "unit" "slice" "journal" "appPid" ] (
            f: lib.allUnique (map (c: c.${f}) configs)
          );
          default = pick paseo.build.launcherConfig;
          work = pick paseo.launchers.work.build.launcherConfig;
          agent = paseo.build.permissionsConfig.agent;
        };
        expected = {
          failed = [ ];
          unique = lib.genAttrs [ "sandbox" "appId" "stateDir" "home" "unit" "slice" "journal" "appPid" ] (_: true);
          default = {
            sandbox = "paseo";
            appId = "sh.paseo.Paseo";
            app = "Paseo";
            appArgs = [ ];
            unit = "paseo-app.service";
            stateDir = "/home/alice/.local/share/agent-sandbox/paseo";
            homeDirs = [ "/home/alice/.local/share/agent-sandbox/paseo/home" ];
          };
          work = {
            sandbox = "paseo-work";
            appId = "sh.paseo.Paseo.work";
            app = "Paseo";
            appArgs = [ ];
            unit = "paseo-work-app.service";
            stateDir = "/home/alice/.local/share/agent-sandbox/paseo-work";
            homeDirs = [ "/home/alice/.local/share/agent-sandbox/paseo-work/home" ];
          };
          agent = "Paseo";
        };
      };
    testPaseoState =
      let
        vars = l: {
          inherit (l.build.stateVars)
            PASEO_CONFIG
            CLAUDE_JSON
            MCP_RECORD
            ;
          inherit (l.build.launcherConfig) homeDirs;
          mounts = lib.filter (lib.hasPrefix "/home/alice/") (lib.attrNames l.permissions.mounts);
        };
        boundWith =
          rw:
          (withPaseo {
            permissions.mounts = {
              "/home/alice/.paseo" = {
                src = "/srv/paseo";
                inherit rw;
              };
              "/home/alice/.claude.json" = {
                src = "/srv/claude.json";
                rw = true;
              };
            };
          }).config.home-manager.users.alice.agent-sandbox.paseo;
        h = "/home/alice/.local/share/agent-sandbox/paseo/home";
      in
      {
        expr = {
          default = vars paseo;
          bound = vars (boundWith true);
          readOnly = vars (boundWith false);
        };
        expected = {
          default = {
            PASEO_CONFIG = "${h}/.paseo/config.json";
            CLAUDE_JSON = "${h}/.claude.json";
            MCP_RECORD = "${h}/.local/state/agent-sandbox/mcp-servers.json";
            homeDirs = [ h ];
            mounts = [ ];
          };
          bound = {
            PASEO_CONFIG = "/srv/paseo/config.json";
            CLAUDE_JSON = "";
            MCP_RECORD = "${h}/.local/state/agent-sandbox/mcp-servers.json";
            homeDirs = [
              h
              "/srv/paseo"
            ];
            mounts = [
              "/home/alice/.claude.json"
              "/home/alice/.paseo"
            ];
          };
          readOnly = {
            PASEO_CONFIG = "${h}/.paseo/config.json";
            CLAUDE_JSON = "";
            MCP_RECORD = "${h}/.local/state/agent-sandbox/mcp-servers.json";
            homeDirs = [ h ];
            mounts = [
              "/home/alice/.claude.json"
              "/home/alice/.paseo"
            ];
          };
        };
      };
    testPaseoMcp =
      let
        p =
          (withPaseoCfg { permissions.broker.enable = true; } {
            programs.mcp = {
              enable = true;
              servers.plain = {
                command = "/srv/bin/plain";
                args = [ "x" ];
              };
            };
          }).config.home-manager.users.alice.agent-sandbox.paseo;
      in
      {
        expr = {
          servers = lib.attrNames p.build.mcpServers;
          plain = p.build.mcpServers.plain;
          claudeMd = p.files."/etc/claude-code/CLAUDE.md".text;
          codex = lib.hasSuffix "-paseo-codex-config.toml" (toString p.files."/etc/codex/config.toml".source);
        };
        expected = {
          servers = [
            "permissions"
            "plain"
          ];
          plain = {
            command = "/srv/bin/plain";
            args = [ "x" ];
          };
          claudeMd = "@/etc/agent-sandbox/environment.md\n";
          codex = true;
        };
      };
    testPaseoEnvironmentDocOff = {
      expr =
        (withPaseoCfg { environmentDoc = false; } { })
        .config.home-manager.users.alice.agent-sandbox.paseo.files."/etc/claude-code/CLAUDE.md".enable;
      expected = false;
    };
    testEnvironmentFiles =
      let
        replacement = pkgs.writeText "replacement.memo" "";
        files = (withPaseo {
          files."/etc/agent-sandbox/core.memo".enable = false;
          files."/etc/agent-sandbox/app.memo".source = replacement;
        }).config.home-manager.users.alice.agent-sandbox.paseo.files;
      in
      {
        expr = {
          core = files."/etc/agent-sandbox/core.memo".enable;
          app = files."/etc/agent-sandbox/app.memo".source == replacement;
          launcher = files."/etc/agent-sandbox/launcher.memo".enable;
          doc = files."/etc/agent-sandbox/environment.md".enable;
          sw = files."/run/current-system/sw".enable;
        };
        expected = {
          core = false;
          app = true;
          launcher = true;
          doc = true;
          sw = true;
        };
      };
    testPaseoOpencodeUnset =
      let
        hasFile = cfg: (withPaseo cfg).config.home-manager.users.alice.agent-sandbox.paseo.files ? "/etc/opencode/opencode.json";
      in
      {
        expr = map hasFile [
          { }
          { environmentDoc = false; }
        ];
        expected = [
          true
          false
        ];
      };
    testInstructions =
      let
        claudeDesktop =
          cfg:
          (system.extendModules { modules = [ { home-manager.users.alice.agent-sandbox.claude-desktop = cfg; } ]; })
          .config.home-manager.users.alice.agent-sandbox.claude-desktop.files;
        paseoMd =
          cfg:
          (withPaseo cfg)
          .config.home-manager.users.alice.agent-sandbox.paseo.files."/etc/claude-code/CLAUDE.md";
        managed = pkgs.writeText "managed" "managed\n";
        instructions = "Run memo.\n";
      in
      {
        expr = {
          claudeDesktop = (claudeDesktop { inherit instructions; })."/etc/claude-code/CLAUDE.md".text;
          claudeDesktopUnset = (claudeDesktop { }) ? "/etc/claude-code/CLAUDE.md";
          claudeDesktopOwn =
            let
              f =
                (claudeDesktop { files."/etc/claude-code/CLAUDE.md".source = lib.mkForce managed; })
                ."/etc/claude-code/CLAUDE.md";
            in
            [
              f.enable
              (toString f.source)
            ];
          paseo = (paseoMd { inherit instructions; }).text;
          paseoDocOff = {
            inherit
              (paseoMd {
                inherit instructions;
                environmentDoc = false;
              })
              enable
              text
              ;
          };
        };
        expected = {
          claudeDesktop = instructions;
          claudeDesktopUnset = false;
          claudeDesktopOwn = [
            true
            (toString managed)
          ];
          paseo = "@/etc/agent-sandbox/environment.md\n\n" + instructions;
          paseoDocOff = {
            enable = true;
            text = instructions;
          };
        };
      };
    testPaseoAssertions = {
      expr = map (a: a.message) (
        failedAssertions (
          withPaseoCfg
            {
              build.appArgs = [ "--ozone-platform=wayland" ];
              env.APPIMAGE = "/x";
              launchers.work.env.PASEO_DESKTOP_WINDOW_CONTROLS = "1";
              codex.settings = {
                analytics.enabled = false;
                developer_instructions = "Run memo.";
                mcp_servers.own.command = "/srv/bin/own";
              };
              launchers.work.codex.settings.mcp_servers = { };
            }
            {
              programs.mcp = {
                enable = true;
                servers.paseo.command = "/srv/bin/paseo";
                servers.remote.url = "https://example.com/mcp";
              };
            }
        )
      );
      expected = [
        "agent-sandbox.paseo: mcpServers.paseo has the name of the server Paseo gives its agents itself; rename the server"
        "agent-sandbox.paseo: codex.settings sets developer_instructions and mcp_servers, which the module writes from instructions and mcpServers; set those instead"
        "agent-sandbox.paseo: env must not set PASEO_DESKTOP_WINDOW_CONTROLS (Paseo throws at startup when packaged) or APPIMAGE (electron-updater would update the app)"
        "agent-sandbox.paseo: Paseo takes no arguments but an absolute directory and a paseo:// link to an agent, a workspace or a screen, and runs as its CLI on any other; pass Chromium's switches in env.PASEO_ELECTRON_FLAGS"
        "agent-sandbox.paseo: mcpServers.remote is a remote server (url), and the app starts local ones alone, from their command; switch it off with mcpServers.remote.enabled = false"
        "agent-sandbox.paseo: launchers.work.mcpServers.paseo has the name of the server Paseo gives its agents itself; rename the server"
        "agent-sandbox.paseo: launchers.work.codex.settings sets mcp_servers, which the module writes from instructions and mcpServers; set those instead"
        "agent-sandbox.paseo: launchers.work.env must not set PASEO_DESKTOP_WINDOW_CONTROLS (Paseo throws at startup when packaged) or APPIMAGE (electron-updater would update the app)"
        "agent-sandbox.paseo: launchers.work.mcpServers.remote is a remote server (url), and the app starts local ones alone, from their command; switch it off with mcpServers.remote.enabled = false"
        # programs.mcp reaches Claude Desktop too.
        "agent-sandbox.claude-desktop: mcpServers.remote is a remote server (url), and the app starts local ones alone, from their command; switch it off with mcpServers.remote.enabled = false"
        "agent-sandbox.claude-desktop: launchers.work.mcpServers.remote is a remote server (url), and the app starts local ones alone, from their command; switch it off with mcpServers.remote.enabled = false"
      ];
    };
    testPaseoPlugins =
      let
        # The file of them can't be read at evaluation, so this rebuilds what it holds.
        entries =
          l:
          lib.mapAttrs (_: p: {
            source = "directory";
            path = "${p.source}";
            inherit (p) enabled;
          }) l.plugins;
        dir = path: enabled: {
          source = "directory";
          inherit path enabled;
        };
        roots = l: map toString l.build.storeRoots;
      in
      {
        expr = {
          default = entries paseo;
          work = entries paseo.launchers.work;
          none = entries (withPaseo { }).config.home-manager.users.alice.agent-sandbox.paseo;
          inClosure = lib.elem paseo.build.stateVars.PLUGINS (roots paseo);
          record = paseo.launchers.work.build.stateVars.PLUGIN_RECORD;
        };
        expected = {
          default = {
            greet = dir "${paseoPlugin "greet"}" true;
            quiet = dir "${paseoPlugin "quiet"}" false;
          };
          work.greet = dir "${paseoPlugin "work-greet"}" true;
          none = { };
          inClosure = true;
          record = "/home/alice/.local/share/agent-sandbox/paseo-work/home/.local/state/agent-sandbox/paseo-plugins.json";
        };
      };
    testPaseoSettings =
      let
        file = l: l.build.stateVars.PASEO_SETTINGS;
        roots = l: map toString l.build.storeRoots;
      in
      {
        expr = {
          default = paseo.build.settings;
          work = paseo.launchers.work.build.settings;
          inClosure = lib.elem (file paseo) (roots paseo);
          workInClosure = lib.elem (file paseo.launchers.work) (roots paseo.launchers.work);
        };
        expected = {
          default = {
            daemon.relay = {
              enabled = true;
              endpoint = "relay.example.org:443";
              useTls = true;
            };
            daemon.cors.allowedOrigins = [ "https://paseo.example.org" ];
            app.baseUrl = "https://paseo.example.org";
          };
          work = { };
          inClosure = true;
          workInClosure = true;
        };
      };
    testPaseoSettingsAssertions = {
      expr = map (a: a.message) (
        failedAssertions (withPaseo {
          settings.daemon.auth.password = "$2b$10$hash";
          settings.daemon.listen = "127.0.0.1:6767";
          launchers.work.settings.plugins.review = {
            source = "directory";
            path = "/srv/review";
          };
        })
      );
      expected = [
        "agent-sandbox.paseo: settings must not set daemon.auth: it would put the daemon's password in the Nix store. Set it with `paseo daemon set-password`"
        "agent-sandbox.paseo: launchers.work.settings must not set plugins, which the option plugins sets"
      ];
    };
    testPaseoPluginAssertions = {
      expr = map (a: a.message) (
        failedAssertions (withPaseo {
          plugins.Review = paseoPlugin "review";
          launchers.work.plugins."1st" = paseoPlugin "first";
        })
      );
      expected = [
        "agent-sandbox.paseo: plugins.Review: a Paseo plugin ID is a lowercase letter, then lowercase letters, digits and -"
        "agent-sandbox.paseo: launchers.work.plugins.1st: a Paseo plugin ID is a lowercase letter, then lowercase letters, digits and -"
      ];
    };
    testSandboxNameCollision = {
      expr = map (a: a.message) (failedAssertions (withStandIn "claude-desktop-work"));
      expected = [
        "agent-sandbox: two sandboxes share a name, which their units, state dirs and the helpers' names would share too: claude-desktop-work. A launcher's name joins its app's with a -, so rename the launcher"
      ];
    };
    testAppIdCollision = {
      expr = map (a: a.message) (failedAssertions (withStandInCfg { appId = "com.anthropic.Claude.work"; } { }));
      expected = [
        "agent-sandbox: two sandboxes share an app ID, by which the launcher and the permissions broker find a running sandbox: com.anthropic.Claude.work. A named launcher's is its app's with .<name>"
      ];
    };
    testAppName = {
      expr = map (a: a.message) (failedAssertions (withStandInCfg { name = "Stand-in"; } { }));
      expected = [
        "agent-sandbox: the app's name Stand-in must match [a-z][a-z0-9-]* and be at most ${toString sandboxNameMax} characters, as the names of its sandboxes start with it"
      ];
    };
    testCrossAppState =
      let
        sys = withStandInCfg { } {
          agent-sandbox.claude-desktop.permissions.mounts."/srv/si".src = "/home/alice/.local/share/agent-sandbox/stand-in/home/x";
          agent-sandbox.stand-in.launchers.work.permissions.mounts."/srv/cd".src =
            "/home/alice/.local/share/agent-sandbox/claude-desktop-work";
          agent-sandbox.claude-desktop.launchers.work.permissions.broker.enable = true;
          agent-sandbox.stand-in.permissions.broker.enable = true;
        };
        hm = sys.config.home-manager.users.alice.agent-sandbox;
      in
      {
        expr = {
          failed = map (a: a.message) (failedAssertions sys);
          roots = map (c: { inherit (c) stateRoot stateDir runtimeDir; }) [
            hm.claude-desktop.launchers.work.build.permissionsConfig
            hm.stand-in.build.permissionsConfig
          ];
        };
        expected = {
          failed = [
            "agent-sandbox.claude-desktop: permissions.mounts.\"/srv/si\" binds /home/alice/.local/share/agent-sandbox/stand-in/home/x, which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or agent-sandbox dir; no sandbox may reach those"
            "agent-sandbox.stand-in: launchers.work.permissions.mounts.\"/srv/cd\" binds /home/alice/.local/share/agent-sandbox/claude-desktop-work, which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or agent-sandbox dir; no sandbox may reach those"
          ];
          roots =
            map
              (s: {
                stateRoot = "/home/alice/.local/share/agent-sandbox";
                stateDir = "/home/alice/.local/share/agent-sandbox/${s}";
                runtimeDir = "agent-sandbox";
              })
              [
                "claude-desktop-work"
                "stand-in"
              ];
        };
      };
    # Every broker takes its exclusive locks there.
    testLockDirBind = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (enabled // { permissions.mounts."/srv/locks".src = "/run/user/1000/agent-sandbox/locks"; })
        )
      );
      expected = [
        "agent-sandbox.claude-desktop: permissions.mounts.\"/srv/locks\" binds /run/user/1000/agent-sandbox/locks, which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or agent-sandbox dir; no sandbox may reach those"
      ];
    };
    testLauncherNetnsAssertion = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (enabled // { launchers.work.sandbox.bubblewrap.network = lib.mkOverride 10 true; })
        )
      );
      expected = [
        "agent-sandbox.claude-desktop: the sandbox always gets its own netns with a netkit pair; launchers.work.sandbox must not change bubblewrap.network"
      ];
    };
    testDbusDefaults = {
      expr =
        let
          c =
            (nixos (
              lib.recursiveUpdate enabled {
                features.tray.enable = true;
                permissions.bus."org.freedesktop.portal.Desktop".call = [ "org.freedesktop.portal.Email.*" ];
                launchers.work.features.tray.enable = true;
              }
            )).config.home-manager.users.alice.agent-sandbox.claude-desktop;
        in
        {
          default = lib.attrNames c.permissions.bus;
          work = lib.attrNames c.launchers.work.permissions.bus;
          portal = lib.length c.permissions.bus."org.freedesktop.portal.Desktop".call;
          workPortal = lib.length c.launchers.work.permissions.bus."org.freedesktop.portal.Desktop".call;
          systemBus = map (l: l.build.sandboxed.config.dbus.system.enable) [
            c
            c.launchers.work
          ];
        };
      expected = {
        systemBus = [
          false
          false
        ];
        default = [
          "org.freedesktop.StatusNotifierItem-100-1"
          "org.freedesktop.portal.Desktop"
          "org.kde.StatusNotifierWatcher"
        ];
        work = [
          "org.freedesktop.StatusNotifierItem-101-1"
          "org.freedesktop.portal.Desktop"
          "org.kde.StatusNotifierWatcher"
        ];
        portal = 6;
        workPortal = 5;
      };
    };
    testDbusAssertions = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              sandbox.dbus.policies."org.test.A" = "talk";
              permissions.bus = {
                "org.test.*".policy = "see";
                "org.freedesktop.DBus".policy = "talk";
                "org.test.Empty" = { };
                "org.test.Fine".policy = "see";
              };
              launchers.work.sandbox.dbus.rules.call."org.test.A" = [ "*" ];
            }
          )
        )
      );
      expected = [
        "agent-sandbox.claude-desktop: sandbox must not set dbus.policies, dbus.rules or dbus.args, which the D-Bus proxy doesn't take; its rules go in permissions.bus"
      ]
      ++
        map
          (
            n:
            "agent-sandbox.claude-desktop: permissions.bus.\"${n}\": a well-known bus name, exact and not the bus driver's, with a policy, a rule or a version"
          )
          [
            "org.freedesktop.DBus"
            "org.test.*"
            "org.test.Empty"
          ]
      ++ [
        "agent-sandbox.claude-desktop: launchers.work.sandbox must not set dbus.policies, dbus.rules or dbus.args, which the D-Bus proxy doesn't take; its rules go in launchers.work.permissions.bus"
      ];
    };
    testDbusRuleAssertions = {
      expr = map (a: lib.head (lib.splitString "; it has" a.message)) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              permissions.bus = {
                "org.test.Good" = {
                  call = [
                    "*"
                    "org.test.I.*"
                    "org.test.I.M"
                    "org.test.I.M@/"
                    "@/a/b"
                    "@/*"
                    "org.test.I.M@/a_1/*"
                    "*@/0"
                    "org.test.I.${lib.strings.replicate 255 "m"}"
                  ];
                  broadcast = [ "org.test.I.S@/a" ];
                  versions = {
                    "org.test.I@/" = 0;
                    "org.test.I@/a_1/b" = 4294967295;
                  };
                };
                "org.test.Bad" = {
                  call = [
                    ""
                    "@"
                    "org.test.I.M@"
                    "@//*"
                    "@/a/"
                    "@/a/*/b"
                    "org.test.I.M@/a@/b"
                    "Iface.*"
                    "org.test..M"
                    "org.test.I.9M"
                    "org.test.I.M-x"
                    " *"
                    "org.test.I.${lib.strings.replicate 256 "m"}"
                  ];
                  broadcast = [ "*.Get" ];
                  versions = lib.genAttrs [
                    "org.test.I"
                    "org.test.I@"
                    "org.test.I@/a/"
                    "org.test.I@/a/*"
                    "org.test.I.*@/a"
                    "I@/a"
                  ] (_: 1);
                };
                "org.test.Edge" = {
                  call = lib.genList (_: "*") 64;
                  versions = lib.genAttrs (map (i: "org.test.I${toString i}@/") (lib.range 1 64)) (_: 1);
                };
                "org.test.Many".broadcast = lib.genList (_: "*") 65;
                "org.test.ManyVersions".versions = lib.genAttrs (map (i: "org.test.I${toString i}@/") (
                  lib.range 1 65
                )) (_: 1);
                "org.test.Big".call = [ "@/${lib.strings.replicate (64 * 1024) "a"}" ];
              };
              # 65 names with the portal.
              launchers.work.permissions.bus = lib.genAttrs (map (i: "org.test.N${toString i}") (lib.range 1 64)) (
                _: { policy = "see"; }
              );
            }
          )
        )
      );
      expected =
        let
          rules = "at most 64 call and 64 broadcast rules, each [METHOD][@PATH], and 64 versions, each IFACE@PATH, as dbus-proxy --help says";
        in
        [
          ''agent-sandbox.claude-desktop: permissions.bus."org.test.Bad": ${rules}, not "", "@", "org.test.I.M@", "@//*", "@/a/", "@/a/*/b", "org.test.I.M@/a@/b", "Iface.*", "org.test..M", "org.test.I.9M", "org.test.I.M-x", " *", "org.test.I.${lib.strings.replicate 256 "m"}", "*.Get", "I@/a", "org.test.I", "org.test.I.*@/a", "org.test.I@", "org.test.I@/a/", "org.test.I@/a/*"''
          ''agent-sandbox.claude-desktop: permissions.bus."org.test.Many": ${rules}''
          ''agent-sandbox.claude-desktop: permissions.bus."org.test.ManyVersions": ${rules}''
          "agent-sandbox.claude-desktop: permissions.bus: at most 64 names and 65536 bytes of JSON, the D-Bus proxy's caps"
          "agent-sandbox.claude-desktop: launchers.work.permissions.bus: at most 64 names and 65536 bytes of JSON, the D-Bus proxy's caps"
        ];
    };
    testLauncherTrays = {
      expr = failedAssertions (
        nixos (
          lib.recursiveUpdate enabled {
            features.tray.enable = true;
            launchers.work.features.tray.enable = true;
          }
        )
      );
      expected = [ ];
    };
    # ~/.claude of work lives in its home, unbound.
    testLauncherMcpRoots = {
      expr = alice.agent-sandbox.claude-desktop.launchers.work.mcpServers.filesystem.args;
      expected = [ "/srv/work" ];
    };
    testMcpRoots = {
      expr = lib.sort lib.lessThan alice.agent-sandbox.claude-desktop.mcpServers.filesystem.args;
      expected = [
        "/home/alice/.claude"
        "/srv/docs"
        "/srv/project"
      ];
    };
    testMcpServers = {
      expr = map (l: lib.attrNames l.build.mcpServers) [
        aliceMcp.agent-sandbox.claude-desktop
        aliceMcp.agent-sandbox.claude-desktop.launchers.work
      ];
      expected = lib.replicate 2 [
        "claude-code"
        "filesystem"
        "plain"
        "secret"
      ];
    };
    testPermissionsMcp = {
      expr =
        map
          (
            l:
            if l.build.mcpServers ? permissions then
              l.build.mcpServers.permissions // { args = lib.take 2 l.build.mcpServers.permissions.args; }
            else
              null
          )
          [
            aliceWork.agent-sandbox.claude-desktop
            aliceWork.agent-sandbox.claude-desktop.launchers.work
          ];
      expected = [
        null
        {
          command = lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.permissions-broker;
          args = [
            "mcp"
            "--commands"
          ];
        }
      ];
    };
    testStandingGrants = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              permissions.grants.vm = { };
              launchers.work.permissions = {
                broker.enable = true;
                folders."/srv/notes" = { };
                sockets.agent = {
                  description = "an agent";
                  path = "/srv/agent.sock";
                };
                sockets.port = {
                  description = "a socket named port";
                  path = "/srv/port.sock";
                };
                grants = {
                  folder = {
                    capability = "folders/folder";
                    params.path = "/srv/notes";
                  };
                  none = { };
                  agent = { };
                  off = {
                    enable = false;
                    capability = "nothing";
                  };
                  port-max = {
                    capability = "port";
                    params = {
                      protocol = "tcp";
                      port = 65535;
                    };
                  };
                  port-sctp = {
                    capability = "port";
                    params = {
                      protocol = "sctp";
                      port = 80;
                    };
                  };
                  port-zero = {
                    capability = "port";
                    params = {
                      protocol = "udp";
                      port = 0;
                    };
                  };
                  port-over = {
                    capability = "port";
                    params = {
                      protocol = "udp";
                      port = 65536;
                    };
                  };
                  port-missing = {
                    capability = "port";
                    params.protocol = "tcp";
                  };
                  port-string = {
                    capability = "port";
                    params = {
                      protocol = "tcp";
                      port = "80";
                    };
                  };
                };
              };
            }
          )
        )
      );
      expected = [
        "agent-sandbox.claude-desktop: permissions.grants needs permissions.broker.enable"
        "agent-sandbox.claude-desktop: permissions.grants.vm: no capability vm in permissions.commands or permissions.sockets"
        "agent-sandbox.claude-desktop: launchers.work.permissions.grants.folder: folders get no standing grants, a folder that should always be there is a bind (permissions.mounts)"
        "agent-sandbox.claude-desktop: launchers.work.permissions.grants.none: no capability none in permissions.commands or permissions.sockets"
      ]
      ++
        map
          (
            n:
            "agent-sandbox.claude-desktop: launchers.work.permissions.grants.${n}: the params of a port grant are protocol (tcp or udp) and port (1 to 65535)"
          )
          [
            "port-missing"
            "port-over"
            "port-sctp"
            "port-string"
            "port-zero"
          ]
      ++ [
        "agent-sandbox.claude-desktop: launchers.work.permissions: port is a capability built into the broker, not a host command or host socket name"
      ];
    };
    testBrokerConfig =
      let
        c =
          (nixos (
            lib.recursiveUpdate enabled {
              launchers.work.permissions = {
                broker.enable = true;
                folders = {
                  "/srv/notes" = { };
                  "/srv/more".rw = true;
                  "/srv/off".enable = false;
                };
                sockets.agent = {
                  description = "an agent";
                  path = "/srv/agent.sock";
                };
                grants = {
                  web = {
                    capability = "port";
                    params = {
                      protocol = "tcp";
                      port = 8080;
                    };
                  };
                  agent = { };
                  off = {
                    enable = false;
                    capability = "agent";
                  };
                };
              };
            }
          )).config.home-manager.users.alice.agent-sandbox.claude-desktop.launchers.work.build.permissionsConfig;
      in
      {
        expr = {
          inherit (c) folders grants;
        };
        expected = {
          folders = [
            {
              path = "/srv/more";
              rw = true;
            }
            {
              path = "/srv/notes";
              rw = false;
            }
          ];
          grants = [
            {
              capability = "agent";
              params = { };
            }
            {
              capability = "port";
              params = {
                protocol = "tcp";
                port = 8080;
              };
            }
          ];
        };
      };
    testSocketAssertions = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              launchers.work.permissions = {
                broker.enable = true;
                commands.vm = {
                  description = "a VM";
                  consent.title = "use the VM";
                  commands.shot = {
                    description = "a screenshot";
                    consent = "Take screenshots";
                    run = [ "/srv/shot" ];
                  };
                };
                sockets = {
                  ok = {
                    description = "fine";
                    path = "$XDG_RUNTIME_DIR/ssh-agent.sock";
                  };
                  vms = {
                    description = "fine, by instance";
                    bounding.vm = {
                      type = "string";
                      description = "the VM";
                      instances = "\${XDG_RUNTIME_DIR}/vms/*/console.sock";
                    };
                  };
                  a_b = {
                    description = "bad name";
                    path = "/srv/a.sock";
                  };
                  vm = {
                    description = "a host commands' name";
                    path = "/srv/vm.sock";
                  };
                  neither.description = "no path, no glob";
                  both = {
                    description = "a path and a glob";
                    path = "/srv/a.sock";
                    bounding.vm = {
                      type = "string";
                      description = "the VM";
                      instances = "/srv/*.sock";
                    };
                  };
                  bus = {
                    description = "the session bus";
                    path = "$XDG_RUNTIME_DIR/bus";
                  };
                  system = {
                    description = "the system bus";
                    path = "/run/dbus/system_bus_socket";
                  };
                  all = {
                    description = "all of the runtime dir";
                    bounding.s = {
                      type = "string";
                      description = "a socket";
                      instances = "\${XDG_RUNTIME_DIR}/*";
                    };
                  };
                  control = {
                    description = "a launcher's control socket";
                    path = "/run/user/1000/agent-sandbox/claude-desktop-permissions-control.sock";
                  };
                  proxy = {
                    description = "nixpak's D-Bus proxy";
                    path = "$XDG_RUNTIME_DIR/nixpak-bus-1";
                  };
                  manager = {
                    description = "the systemd user manager";
                    path = "$XDG_RUNTIME_DIR/systemd/private";
                  };
                  managers = {
                    description = "the systemd user manager, by glob";
                    bounding.s = {
                      type = "string";
                      description = "a socket";
                      instances = "$XDG_RUNTIME_DIR/systemd/*";
                    };
                  };
                  atspi = {
                    description = "the accessibility bus";
                    path = "$XDG_RUNTIME_DIR/at-spi/bus_0";
                  };
                  procalias = {
                    description = "a /proc alias of the session bus";
                    path = "/proc/self/root/run/user/1000/bus";
                  };
                  varrun = {
                    description = "/var/run's alias of the session bus";
                    path = "/var/run/user/1000/bus";
                  };
                  dotted = {
                    description = "not clean";
                    path = "$XDG_RUNTIME_DIR/vms/../bus";
                  };
                  lllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllll = {
                    description = "a name too long for an address";
                    path = "/srv/l.sock";
                  };
                  anyvar = {
                    description = "a glob that could match /var/run";
                    bounding.s = {
                      type = "string";
                      description = "a socket";
                      instances = "/var/*/bus";
                    };
                  };
                  anyrun = {
                    description = "a glob that could match /run/dbus";
                    bounding.s = {
                      type = "string";
                      description = "a socket";
                      instances = "/run/*/x.sock";
                    };
                  };
                };
              };
            }
          )
        )
      );
      expected = map (m: "agent-sandbox.claude-desktop: launchers.work.permissions.sockets.${m}") [
        "a_b: a name of at most 80 letters, digits and - that no host commands have, and a path or one described string bounding argument with instances"
        "all: $XDG_RUNTIME_DIR/* is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "anyrun: /run/*/x.sock is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "anyvar: /var/*/bus is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "atspi: $XDG_RUNTIME_DIR/at-spi/bus_0 is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "both: a name of at most 80 letters, digits and - that no host commands have, and a path or one described string bounding argument with instances"
        "bus: $XDG_RUNTIME_DIR/bus is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "control: /run/user/1000/agent-sandbox/claude-desktop-permissions-control.sock is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "dotted: $XDG_RUNTIME_DIR/vms/../bus is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "lllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllllll: a name of at most 80 letters, digits and - that no host commands have, and a path or one described string bounding argument with instances"
        "manager: $XDG_RUNTIME_DIR/systemd/private is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "managers: $XDG_RUNTIME_DIR/systemd/* is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "neither: a name of at most 80 letters, digits and - that no host commands have, and a path or one described string bounding argument with instances"
        "neither:  is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "procalias: /proc/self/root/run/user/1000/bus is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "proxy: $XDG_RUNTIME_DIR/nixpak-bus-1 is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "system: /run/dbus/system_bus_socket is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "varrun: /var/run/user/1000/bus is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "vm: a name of at most 80 letters, digits and - that no host commands have, and a path or one described string bounding argument with instances"
      ];
    };
    testCommandAssertions = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              launchers.work.permissions = {
                broker.enable = true;
                commands.a_b = {
                  description = "bad name";
                  consent.title = "use it";
                  commands.c = {
                    description = "fine";
                    consent = "Do it";
                    run = [ "/bin/true" ];
                  };
                };
                commands.vm = {
                  description = "a VM";
                  consent.title = "use the VM";
                  bounding.vm.type = "string";
                  commands.ok = {
                    description = "a JSON result";
                    consent = "Read it";
                    result = "application/json";
                    run = [ "/bin/true" ];
                  };
                  commands.shot = {
                    description = "an argument named reason";
                    consent = "Take screenshots";
                    arguments.reason = {
                      type = "string";
                      description = "r";
                    };
                    run = [ "/bin/true" ];
                  };
                };
                commands.mute = {
                  description = "for Claude only";
                  commands.a = {
                    description = "no phrase";
                    run = [ "/bin/true" ];
                  };
                  commands.b = {
                    description = "two lines";
                    consent = "Look\nAllowed by the host";
                    run = [ "/bin/true" ];
                  };
                  commands.c = {
                    description = "too long";
                    consent = lib.concatStrings (lib.replicate 81 "x");
                    run = [ "/bin/true" ];
                  };
                  commands.d = {
                    description = "80 characters, fine";
                    consent = lib.concatStrings (lib.replicate 80 "x");
                    run = [ "/bin/true" ];
                  };
                  # The broker counts characters. In bytes, the Danish one at the cap is 87 and the CJK one 240.
                  commands.e = {
                    description = "Danish";
                    consent = "Læs og ret filer på din virtuelle maskine, Åse";
                    run = [ "/bin/true" ];
                  };
                  commands.f = {
                    description = "Danish at the cap";
                    consent = "Ændr, flyt og slet filer på den virtuelle maskine også når den kører, på én gang";
                    run = [ "/bin/true" ];
                  };
                  commands.g = {
                    description = "CJK at the cap";
                    consent = lib.concatStrings (lib.replicate 80 "画");
                    run = [ "/bin/true" ];
                  };
                  commands.h = {
                    description = "CJK past the cap";
                    consent = lib.concatStrings (lib.replicate 81 "画");
                    run = [ "/bin/true" ];
                  };
                  commands.i = {
                    description = "Danish past the cap";
                    consent = "Ændr, flyt og slet filer på den virtuelle maskine, også når den kører, på én gang";
                    run = [ "/bin/true" ];
                  };
                };
              };
            }
          )
        )
      );
      expected = [
        "agent-sandbox.claude-desktop: launchers.work.permissions.commands.a_b: a name of letters, digits and -, and at least one command"
        "agent-sandbox.claude-desktop: launchers.work.permissions.commands.mute: consent.title, for the user, one line of at most 80 characters"
        "agent-sandbox.claude-desktop: launchers.work.permissions.commands.mute.commands.a: consent, for the user, one line of at most 80 characters"
        "agent-sandbox.claude-desktop: launchers.work.permissions.commands.mute.commands.b: consent, for the user, one line of at most 80 characters"
        "agent-sandbox.claude-desktop: launchers.work.permissions.commands.mute.commands.c: consent, for the user, one line of at most 80 characters"
        "agent-sandbox.claude-desktop: launchers.work.permissions.commands.mute.commands.h: consent, for the user, one line of at most 80 characters"
        "agent-sandbox.claude-desktop: launchers.work.permissions.commands.mute.commands.i: consent, for the user, one line of at most 80 characters"
        "agent-sandbox.claude-desktop: launchers.work.permissions.commands.vm: every bounding argument needs a description, none may be named reason or lease, and none may be an array or multiline"
        "agent-sandbox.claude-desktop: launchers.work.permissions.commands.vm.commands.ok: a name of letters, digits and - (vm_ok at most 64 characters), every argument described, none named reason, lease or as a bounding one, and a result of text or image/*"
        "agent-sandbox.claude-desktop: launchers.work.permissions.commands.vm.commands.shot: a name of letters, digits and - (vm_shot at most 64 characters), every argument described, none named reason, lease or as a bounding one, and a result of text or image/*"
      ];
    };
    # S14
    testBindSpellings = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              permissions.mounts."/srv/a".src = "/run/user//";
              permissions.mounts."/srv/b".src = "/run/./user/1000";
              permissions.mounts."/srv/c".src = "//run/user/1000";
              permissions.mounts."/srv/d".src = "/home/alice/.local/share/agent-sandbox/claude-desktop/home/..";
              permissions.mounts."/srv/e".src = "/home/alice/.local//share/claude-desktop-work";
              permissions.mounts."/srv/f".src = ".local/share/agent-sandbox/claude-desktop-work";
              permissions.mounts."/srv/g".src = "/var/run/user/1000";
              permissions.mounts."/srv/h".src = "/proc/self/root/run/user/1000";
              permissions.mounts."/srv/i".src = "/proc";
              permissions.mounts."/srv/ok".src = "/srv/ok/";
              permissions.mounts."/srv/off" = {
                src = "/run/user//";
                enable = false;
              };
            }
          )
        )
      );
      expected =
        map
          (
            b:
            "agent-sandbox.claude-desktop: permissions.mounts.${b}, which isn't an absolute path in its clean form (no ., .. or empty segments); the checks on what no sandbox may reach read it as written"
          )
          [
            ''"/srv/a" binds /run/user//''
            ''"/srv/b" binds /run/./user/1000''
            ''"/srv/c" binds //run/user/1000''
            ''"/srv/d" binds /home/alice/.local/share/agent-sandbox/claude-desktop/home/..''
            ''"/srv/e" binds /home/alice/.local//share/claude-desktop-work''
            ''"/srv/f" binds .local/share/agent-sandbox/claude-desktop-work''
          ]
        ++
          map
            (
              b:
              "agent-sandbox.claude-desktop: permissions.mounts.${b}, which is /proc or /var/run or lies in one, where every path of the host has another name; no sandbox may reach those"
            )
            [
              ''"/srv/g" binds /var/run/user/1000''
              ''"/srv/h" binds /proc/self/root/run/user/1000''
              ''"/srv/i" binds /proc''
            ];
    };
    # S14
    testStateDevices = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              permissions.devices = {
                "/dev/nvidiactl" = { };
                "/run/user/1000" = { };
                "/home/alice/.local/share/agent-sandbox/claude-desktop-work" = { };
                "/dev/../run/user/1000" = { };
                "/proc/1/root" = { };
                "/run/user/1001".enable = false;
              };
            }
          )
        )
      );
      expected = [
        ''agent-sandbox.claude-desktop: permissions.devices."/dev/../run/user/1000", which isn't an absolute path in its clean form (no ., .. or empty segments); the checks on what no sandbox may reach read it as written''
        ''agent-sandbox.claude-desktop: permissions.devices."/home/alice/.local/share/agent-sandbox/claude-desktop-work", which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or agent-sandbox dir; no sandbox may reach those''
        ''agent-sandbox.claude-desktop: permissions.devices."/proc/1/root", which is /proc or /var/run or lies in one, where every path of the host has another name; no sandbox may reach those''
        ''agent-sandbox.claude-desktop: permissions.devices."/run/user/1000", which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or agent-sandbox dir; no sandbox may reach those''
      ];
    };
    # The schema package of the broker decodes leniently, so a keyword it doesn't read would load and restrict nothing.
    testSchemaKeywords = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              launchers.work.permissions = {
                broker.enable = true;
                commands.vm = {
                  description = "a VM";
                  consent.title = "use the VM";
                  bounding.vm = {
                    type = "string";
                    description = "the VM";
                    const = "win11";
                  };
                  bounding.disk.description = "the disk";
                  commands.type = {
                    description = "typing";
                    consent = "Type text";
                    run = [ "/srv/type" ];
                    arguments.text = {
                      type = "string";
                      description = "the text";
                      maxlength = 10;
                      minLength = 1;
                    };
                    arguments.keys = {
                      type = "array";
                      description = "the keys";
                      items = {
                        type = "string";
                        format = "key";
                      };
                    };
                    arguments.flat = "string";
                  };
                };
                commands.all = {
                  description = "every keyword";
                  consent.title = "use every keyword";
                  bounding.vm = {
                    type = "string";
                    description = "the VM";
                    instances = "/srv/vms/*/console.sock";
                    maxLength = 20;
                    pattern = "[a-z]+";
                  };
                  commands.run = {
                    description = "running";
                    consent = "Run it";
                    run = [ "/srv/run" ];
                    arguments = {
                      n = {
                        type = "integer";
                        description = "a number";
                        minimum = 0;
                        maximum = 9;
                      };
                      s = {
                        type = "string";
                        description = "a string";
                        opaque = true;
                        enum = [ "a" ];
                      };
                      t = {
                        type = "string";
                        description = "lines";
                        multiline = true;
                      };
                      l = {
                        type = "array";
                        description = "a list";
                        maxItems = 3;
                        items.type = "boolean";
                      };
                    };
                  };
                };
                sockets.vms = {
                  description = "a console";
                  bounding.vm = {
                    type = "string";
                    description = "the VM";
                    instances = "/srv/vms/*/console.sock";
                    minLength = 1;
                  };
                };
              };
            }
          )
        )
      );
      expected =
        map
          (
            m:
            "agent-sandbox.claude-desktop: launchers.work.permissions.${m.at}: a schema of the broker's has a type of string, boolean, integer, number, array and of keywords type, description, opaque, multiline, maxLength, pattern, enum, minimum, maximum, items, maxItems, instances alone, any other it would ignore; not ${m.keys}"
          )
          [
            {
              at = "sockets.vms";
              keys = "vm.minLength";
            }
            {
              at = "commands.vm";
              keys = "disk.type, vm.const";
            }
            {
              at = "commands.vm.commands.type";
              keys = "flat.(not an object), keys.items.format, text.maxlength, text.minLength";
            }
          ]
        ++ [
          "agent-sandbox.claude-desktop: launchers.work.permissions.commands.vm.commands.type: a name of letters, digits and - (vm_type at most 64 characters), every argument described, none named reason, lease or as a bounding one, and a result of text or image/*"
        ];
    };
    testSocketGrantedBy =
      let
        vmCommands = extra: {
          description = "a VM";
          consent.title = "use the VM";
          bounding = {
            vm = {
              type = "string";
              description = "the VM";
            };
          }
          // extra;
          commands.shot = {
            description = "a screenshot";
            consent = "Take screenshots";
            result = "image/png";
            run = [ "/srv/shot" ];
          };
        };
        console = grantedBy: name: {
          description = "a VM's UI";
          inherit grantedBy;
          bounding.${name} = {
            type = "string";
            description = "the VM";
            instances = "/srv/vms/*.sock";
          };
        };
        work =
          permissions:
          (nixos (
            lib.recursiveUpdate enabled {
              launchers.work.permissions = {
                broker.enable = true;
              }
              // permissions;
            }
          ));
        good = work {
          commands.vm = vmCommands { };
          sockets.ui = console "vm" "vm";
        };
      in
      {
        expr = {
          config =
            (lib.head good.config.home-manager.users.alice.agent-sandbox.claude-desktop.launchers.work.build.permissionsConfig.sockets)
            .grantedBy;
          good = failedAssertions good;
          bad = map (a: a.message) (
            failedAssertions (work {
              commands.vm = vmCommands { };
              commands.more = vmCommands {
                mode = {
                  type = "string";
                  description = "a mode";
                };
              };
              sockets = {
                missing = console "nothing" "vm";
                renamed = console "vm" "name";
                wider = console "more" "vm";
                ui = console "vm" "vm";
              };
              grants.standing-ui = {
                capability = "ui";
                params.vm = "win11";
              };
            })
          );
        };
        expected = {
          config = "vm";
          good = [ ];
          bad = map (m: "agent-sandbox.claude-desktop: launchers.work.permissions.${m}") [
            "grants.standing-ui: ui comes with grants of vm, make that one standing"
            "sockets.missing: grantedBy names a capability of permissions.commands whose bounding arguments are the socket's, by name"
            "sockets.renamed: grantedBy names a capability of permissions.commands whose bounding arguments are the socket's, by name"
            "sockets.wider: grantedBy names a capability of permissions.commands whose bounding arguments are the socket's, by name"
          ];
        };
      };
    testSocketAgreement = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              launchers.work.permissions = {
                broker.enable = true;
                sockets =
                  lib.mapAttrs
                    (_: instances: {
                      description = "by instance";
                      bounding.s = {
                        type = "string";
                        description = "a socket";
                        inherit instances;
                      };
                    })
                    {
                      glob-one = "/srv/socks/*.sock";
                      glob-two = "/srv/*/*.sock";
                      glob-mark = "/srv/*/?.sock";
                      glob-class = "/srv/*/[ab].sock";
                      glob-none = "/srv/a.sock";
                    }
                  // {
                    home = {
                      description = "below the home directory";
                      path = "~/.gnupg/S.gpg-agent";
                    };
                    tilde = {
                      description = "the home directory";
                      path = "~";
                    };
                    variable = {
                      description = "a variable the daemon would expand";
                      path = "/run/user/1000/\${EMPTY}bus";
                    };
                    variables = {
                      description = "the runtime dir twice";
                      path = "$XDG_RUNTIME_DIR/x/$XDG_RUNTIME_DIR/bus";
                    };
                    undescribed = {
                      description = "";
                      path = "/srv/a.sock";
                    };
                  };
              };
            }
          )
        )
      );
      expected = map (m: "agent-sandbox.claude-desktop: launchers.work.permissions.sockets.${m}") [
        "glob-class: instances is a glob with one * and no ? or [, on a string"
        "glob-mark: instances is a glob with one * and no ? or [, on a string"
        "glob-none: instances is a glob with one * and no ? or [, on a string"
        "glob-two: instances is a glob with one * and no ? or [, on a string"
        "tilde: ~ is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "undescribed: a description, which the consent names"
        "variable: /run/user/1000/\${EMPTY}bus is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
        "variables: $XDG_RUNTIME_DIR/x/$XDG_RUNTIME_DIR/bus is refused: a clean path, and nothing that is or could match a D-Bus bus, the systemd user manager, /proc, /var/run, $XDG_RUNTIME_DIR as a whole or the launchers' own sockets"
      ];
    };
    testCommandAgreement = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              launchers.work.permissions = {
                broker.enable = true;
                commands =
                  lib.mapAttrs
                    (
                      _: c:
                      lib.recursiveUpdate {
                        description = "a VM";
                        consent.title = "use the VM";
                        commands.shot = {
                          description = "a screenshot";
                          consent = "Take screenshots";
                          run = [ "/srv/shot" ];
                        };
                      } c
                    )
                    {
                      ok.bounding.vm = {
                        type = "string";
                        description = "the VM";
                        instances = "$XDG_RUNTIME_DIR/vms/*/qmp.sock";
                      };
                      two.bounding = {
                        vm = {
                          type = "string";
                          description = "the VM";
                          instances = "/srv/vms/*";
                        };
                        disk = {
                          type = "string";
                          description = "the disk";
                          instances = "/srv/disks/*";
                        };
                      };
                      stars.bounding.vm = {
                        type = "string";
                        description = "the VM";
                        instances = "/srv/*/*";
                      };
                      number.bounding.vm = {
                        type = "integer";
                        description = "the VM";
                        instances = "/srv/vms/*";
                      };
                      free.commands.shot.arguments.screen = {
                        type = "string";
                        description = "the screen";
                        instances = "/srv/screens/*";
                      };
                      silent.commands.shot.description = "";
                      idle.commands.shot.run = lib.mkForce [ ];
                    };
              };
            }
          )
        )
      );
      expected = map (m: "agent-sandbox.claude-desktop: launchers.work.permissions.commands.${m}") [
        "free.commands.shot: a description, what it runs (run), and instances on bounding arguments only"
        "idle.commands.shot: a description, what it runs (run), and instances on bounding arguments only"
        "number: at most one bounding argument with instances, a glob with one * and no ? or [, on a string"
        "silent.commands.shot: a description, what it runs (run), and instances on bounding arguments only"
        "stars: at most one bounding argument with instances, a glob with one * and no ? or [, on a string"
        "two: at most one bounding argument with instances, a glob with one * and no ? or [, on a string"
      ];
    };
    testStandingGrantParams = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              launchers.work.permissions = {
                broker.enable = true;
                commands.vm = {
                  description = "a VM";
                  consent.title = "use the VM";
                  bounding = {
                    vm = {
                      type = "string";
                      description = "the VM";
                      enum = [
                        "win11"
                        "win10"
                      ];
                    };
                    screen = {
                      type = "integer";
                      description = "the screen";
                      minimum = 0;
                      maximum = 3;
                    };
                    label = {
                      type = "string";
                      description = "a label";
                      maxLength = 4;
                    };
                  };
                  commands.shot = {
                    description = "a screenshot";
                    consent = "Take screenshots";
                    run = [ "/srv/shot" ];
                  };
                };
                sockets.agent = {
                  description = "an agent";
                  path = "/srv/agent.sock";
                };
                grants = {
                  vm-ok = {
                    capability = "vm";
                    params = {
                      vm = "win11";
                      screen = 3;
                      label = "æøå!";
                    };
                  };
                  # Valid, and a grant apart from vm-ok: a bounding argument left out is a value of its own.
                  vm = { };
                  agent = { };
                  vm-host = {
                    capability = "vm";
                    params.host = "example";
                  };
                  vm-range = {
                    capability = "vm";
                    params = {
                      vm = "win7";
                      screen = 4;
                      label = "label";
                    };
                  };
                  vm-types = {
                    capability = "vm";
                    params = {
                      vm = 11;
                      screen = "0";
                      label = "a\nb";
                    };
                  };
                  vm-list = {
                    capability = "vm";
                    params = [ "win11" ];
                  };
                  agent-param = {
                    capability = "agent";
                    params.socket = "other";
                  };
                  agent-again.capability = "agent";
                  port = {
                    params = {
                      protocol = "tcp";
                      port = 3000;
                    };
                  };
                  port-again = {
                    capability = "port";
                    params = {
                      port = 3000;
                      protocol = "tcp";
                    };
                  };
                  port-off = {
                    enable = false;
                    capability = "port";
                    params = {
                      protocol = "tcp";
                      port = 3000;
                    };
                  };
                  port-string = {
                    capability = "port";
                    params = "tcp/3000";
                  };
                };
              };
            }
          )
        )
      );
      expected = map (m: "agent-sandbox.claude-desktop: launchers.work.permissions.grants${m}") [
        ".agent-param: the params of a agent grant are values of its bounding arguments (), each one its schema takes, not socket"
        ".port-string: the params of a port grant are protocol (tcp or udp) and port (1 to 65535)"
        ".vm-host: the params of a vm grant are values of its bounding arguments (label, screen, vm), each one its schema takes, not host"
        ''.vm-list: the params of a vm grant are values of its bounding arguments (label, screen, vm), each one its schema takes, not ["win11"]''
        ".vm-range: the params of a vm grant are values of its bounding arguments (label, screen, vm), each one its schema takes, not label, screen, vm"
        ".vm-types: the params of a vm grant are values of its bounding arguments (label, screen, vm), each one its schema takes, not label, screen, vm"
        ": agent, agent-again are the same grant, agent {}, which the broker takes only once"
        '': port, port-again are the same grant, port {"port":3000,"protocol":"tcp"}, which the broker takes only once''
      ];
    };
    testFeatures =
      let
        of =
          cfg:
          let
            c = (nixos ({ enable = true; } // cfg)).config.home-manager.users.alice.agent-sandbox.claude-desktop;
            nixpak = c.build.sandboxed.config;
            rules = lib.concatMap (r: r.call or [ ] ++ r.broadcast or [ ]) (lib.attrValues c.build.dbusRules);
          in
          {
            on = map (f: f.name) c.build.features;
            inherit (c.build) devices;
            alsa = lib.elem "alsa" c.build.etcEntries;
            egl = lib.any (b: lib.isList b && lib.elemAt b 1 == "/etc/egl") nixpak.bubblewrap.bind.ro;
            gpu = nixpak.gpu.enable;
            drivers = lib.any (p: lib.hasSuffix "-graphics-drivers" "${p}") c.build.storeRoots;
            sockets = lib.attrNames (lib.filterAttrs (_: v: v == true) nixpak.bubblewrap.sockets);
            bus = lib.attrNames c.permissions.bus;
            openUri = lib.filter (lib.hasInfix "OpenURI") rules;
            notification = lib.filter (lib.hasInfix "portal.Notification") rules;
          };
        openUri = [ "org.freedesktop.portal.OpenURI.OpenURI@/org/freedesktop/portal/desktop" ];
        notification = [ "org.freedesktop.portal.Notification.*@/org/freedesktop/portal/desktop" ];
        every = lib.genAttrs [ "audio" "cuda" "gpu" "keep-awake" "kvm" "tray" ] (_: {
          enable = true;
        });
        none = {
          on = [ ];
          devices = [ ];
          alsa = false;
          egl = false;
          gpu = false;
          drivers = false;
          sockets = [ "wayland" ];
          bus = [ "org.freedesktop.portal.Desktop" ];
          openUri = [ ];
          notification = [ ];
        };
        all = {
          on = [
            "audio"
            "cuda"
            "gpu"
            "keep-awake"
            "kvm"
            "notifications"
            "open-uri"
            "tray"
          ];
          alsa = true;
          egl = true;
          gpu = true;
          drivers = true;
          sockets = [
            "pipewire"
            "pulse"
            "wayland"
          ];
          bus = [
            "org.freedesktop.PowerManagement"
            "org.freedesktop.StatusNotifierItem-100-1"
            "org.freedesktop.portal.Desktop"
            "org.kde.StatusNotifierWatcher"
          ];
          inherit openUri notification;
        };
      in
      {
        expr = {
          names = lib.attrNames (nixos { enable = true; })
          .config.home-manager.users.alice.agent-sandbox.claude-desktop.features;
          off = of { };
          openUriOff = of { features.open-uri.enable = false; };
          notificationsOff = of { features.notifications.enable = false; };
          offline = of { permissions.network.enable = false; };
          hostOnly = of { permissions.network.uplink.enable = false; };
          offlineOpenUri = of {
            permissions.network.enable = false;
            features.open-uri.enable = true;
          };
          offlineNotifications = of {
            permissions.network.enable = false;
            features.notifications.enable = true;
          };
          offlineTray = of {
            permissions.network.enable = false;
            features.tray.enable = true;
          };
          offlineTrayFailed = map (a: a.message) (
            failedAssertions (
              nixos (
                lib.recursiveUpdate enabled {
                  permissions.network.enable = false;
                  features.tray.enable = true;
                }
              )
            )
          );
          on = of { features = every; };
          overridden = of {
            features = every;
            permissions.devices."/dev/kvm".enable = false;
            permissions.devices."/dev/nvidia0".enable = false;
          };
          keepAwake =
            (nixos {
              enable = true;
              features.keep-awake.enable = true;
            }).config.home-manager.users.alice.agent-sandbox.claude-desktop.permissions.bus."org.freedesktop.PowerManagement";
        };
        expected = {
          names = [
            "audio"
            "cuda"
            "gpu"
            "keep-awake"
            "kvm"
            "notifications"
            "open-uri"
            "request-send"
            "tray"
          ];
          off = none // {
            on = [
              "notifications"
              "open-uri"
            ];
            inherit openUri notification;
          };
          openUriOff = none // {
            on = [ "notifications" ];
            inherit notification;
          };
          notificationsOff = none // {
            on = [ "open-uri" ];
            inherit openUri;
          };
          offline = none;
          hostOnly = none;
          offlineOpenUri = none // {
            on = [ "open-uri" ];
            inherit openUri;
          };
          offlineNotifications = none // {
            on = [ "notifications" ];
            inherit notification;
          };
          offlineTray = none // {
            on = [ "tray" ];
            bus = [
              "org.freedesktop.StatusNotifierItem-100-1"
              "org.freedesktop.portal.Desktop"
              "org.kde.StatusNotifierWatcher"
            ];
          };
          offlineTrayFailed = [ ];
          on = all // {
            devices = [
              "/dev/kvm"
              "/dev/nvidia-modeset"
              "/dev/nvidia-uvm"
              "/dev/nvidia0"
              "/dev/nvidiactl"
            ];
          };
          overridden = all // {
            devices = [
              "/dev/nvidia-modeset"
              "/dev/nvidia-uvm"
              "/dev/nvidiactl"
            ];
          };
          keepAwake = {
            policy = null;
            call = [
              "org.freedesktop.PowerManagement.Inhibit.Inhibit@/org/freedesktop/PowerManagement/Inhibit"
              "org.freedesktop.PowerManagement.Inhibit.UnInhibit@/org/freedesktop/PowerManagement/Inhibit"
            ];
            broadcast = [ ];
            versions = { };
          };
        };
      };
    testOwnFeatures =
      let
        notes = on: {
          enable = on;
          description = "The notes folder";
          note = "Read-only.";
          permissions = {
            mounts."/srv/notes" = { };
            # Wins over the read-write bind the launcher sets itself.
            mounts."/srv/project".rw = lib.mkForce false;
            devices."/dev/fuse" = { };
            bus."org.test.Notes".policy = "see";
            network.hooks.notes = lib.getExe pkgs.hello;
            folders."/srv/more" = { };
            sockets.notes = {
              description = "the notes socket";
              path = "/srv/notes.sock";
            };
            grants.notes = { };
          };
        };
        of =
          on:
          let
            c =
              (nixos (
                lib.recursiveUpdate enabled {
                  features.notes = notes on;
                  permissions.broker.enable = true;
                  launchers.work.permissions.broker.enable = true;
                }
              )).config.home-manager.users.alice.agent-sandbox.claude-desktop;
            pick = l: {
              features = l.build.permissionsConfig.overview.features;
              notes = l.permissions.mounts ? "/srv/notes";
              fuse = lib.elem "/dev/fuse" l.build.devices;
              bus = l.permissions.bus ? "org.test.Notes";
              hooks = lib.attrNames l.permissions.network.hooks;
              folders = map (f: f.path) l.build.permissionsConfig.folders;
              sockets = map (s: s.name) l.build.permissionsConfig.sockets;
              grants = map (g: g.capability) l.build.permissionsConfig.grants;
            };
          in
          {
            default = pick c // {
              projectRw = c.permissions.mounts."/srv/project".rw;
            };
            work = pick c.launchers.work;
          };
        notifications = {
          name = "notifications";
          description = "Notifications on the host desktop, through the notification portal on the session bus";
          note = "A process in the sandbox chooses what a notification contains, and the host notification server may fetch what it refers to. That is a way to send data out, even with the network off.";
        };
        openUri = {
          name = "open-uri";
          description = "Links open in the host browser, through the OpenURI portal on the session bus";
          note = "A process in the sandbox chooses the URI, and the host fetches it. That is a way to send data out, even with the network off.";
        };
        none = {
          features = [
            notifications
            openUri
          ];
          notes = false;
          fuse = false;
          bus = false;
          hooks = [ ];
          folders = [ ];
          sockets = [ ];
          grants = [ ];
        };
        gpu = {
          name = "gpu";
          description = "/dev/dri and the host's graphics drivers, and NVIDIA's device nodes where they exist";
          note = "Exposes the ioctl interfaces of the host's GPU drivers: a driver bug is a way out of the sandbox.";
        };
        kvm = {
          name = "kvm";
          description = "/dev/kvm, for VMs and NixOS tests in the sandbox";
          note = "Exposes the KVM interface of the host kernel: a KVM bug is a way out of the sandbox.";
        };
      in
      {
        expr = {
          on = of true;
          off = of false;
        };
        expected = {
          on = {
            default = {
              features = [
                gpu
                kvm
                {
                  name = "notes";
                  description = "The notes folder";
                  note = "Read-only.";
                }
                notifications
                openUri
              ];
              notes = true;
              fuse = true;
              bus = true;
              hooks = [ "notes" ];
              folders = [ "/srv/more" ];
              sockets = [ "notes" ];
              grants = [ "notes" ];
              projectRw = false;
            };
            work = none;
          };
          off = {
            default = none // {
              features = [
                gpu
                kvm
                notifications
                openUri
              ];
              projectRw = true;
            };
            work = none;
          };
        };
      };
    testFeatureAssertions = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              features = {
                silent.enable = true;
                blank = {
                  enable = true;
                  description = " ";
                };
                "two words" = {
                  enable = true;
                  description = "a name with a space";
                };
                lines = {
                  enable = true;
                  description = "a note of two lines";
                  note = "one\ntwo";
                };
                runtime = {
                  enable = true;
                  description = "the runtime dir";
                  permissions.mounts."/srv/run".src = "/run/user/1000";
                };
                off = {
                  description = "";
                  permissions.mounts."/srv/off-run".src = "/run/user/1000";
                };
              };
              launchers.work.features.silent.enable = true;
            }
          )
        )
      );
      expected =
        let
          feature =
            n:
            "agent-sandbox.claude-desktop: ${n}: a name of letters, digits and -, a description of one line, and a note of one line or none";
        in
        map feature [
          "features.blank"
          "features.lines"
          "features.silent"
          "features.two words"
        ]
        ++ [
          ''agent-sandbox.claude-desktop: permissions.mounts."/srv/run" binds /run/user/1000, which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or agent-sandbox dir; no sandbox may reach those''
          (feature "launchers.work.features.silent")
        ];
    };
    testMcpServersHmTransform = {
      expr =
        let
          s = aliceMcp.agent-sandbox.claude-desktop.build.mcpServers;
        in
        {
          inherit (s) plain;
          secretWrapped = s.secret.command != "/srv/bin/secret" && !(s.secret ? env);
        };
      expected = {
        plain.command = "/srv/bin/plain";
        secretWrapped = true;
      };
    };
    testMcpServersNeedMcpEnable = {
      expr =
        lib.attrNames
          (withMcp { servers.plain.command = "/srv/bin/plain"; }).agent-sandbox.claude-desktop.build.mcpServers;
      expected = [
        "claude-code"
        "filesystem"
      ];
    };
    testMcpServersOverride =
      let
        a = withMcpCfg aliceMcp.programs.mcp {
          launchers.work.mcpServers = {
            plain.enabled = false;
            secret.args = [ "--verbose" ];
            claude-code.enabled = false;
            filesystem.env.MODE = "ro";
          };
        };
        cd = a.agent-sandbox.claude-desktop;
        work = cd.launchers.work.build.mcpServers;
      in
      {
        expr = {
          default = lib.attrNames cd.build.mcpServers;
          work = lib.attrNames work;
          # The wrapper for the env file holds the args, so new args make a new command.
          secret = work.secret.command != cd.build.mcpServers.secret.command;
          filesystem = {
            inherit (work.filesystem) args env;
            command = work.filesystem.command == cd.build.mcpServers.filesystem.command;
          };
        };
        expected = {
          default = [
            "claude-code"
            "filesystem"
            "plain"
            "secret"
          ];
          work = [
            "filesystem"
            "secret"
          ];
          secret = true;
          filesystem = {
            args = [ "/srv/work" ];
            env.MODE = "ro";
            command = true;
          };
        };
      };
    testMcpServersAssertion = {
      expr = map (a: a.message) (
        lib.filter (a: !a.assertion)
          (withMcpCfg
            {
              enable = true;
              servers = {
                remote.url = "https://example.com/mcp";
                remoteOff = {
                  url = "https://example.com/off";
                  enabled = false;
                };
                filesystem.command = "/srv/bin/fs";
                permissions.command = "/srv/bin/permissions";
                plain.command = "/srv/bin/plain";
              };
            }
            {
              launchers.work = {
                permissions.broker.enable = true;
                mcpServers.plian.enabled = false;
                mcpServers.plain.command = null;
              };
            }
          ).assertions
      );
      expected = [
        "agent-sandbox.claude-desktop: programs.mcp.servers.filesystem has the name of one of the sandbox's own MCP servers; rename it"
        "agent-sandbox.claude-desktop: programs.mcp.servers.permissions has the name of one of the sandbox's own MCP servers; rename it"
        "agent-sandbox.claude-desktop: mcpServers.remote is a remote server (url), and the app starts local ones alone, from their command; switch it off with mcpServers.remote.enabled = false"
        "agent-sandbox.claude-desktop: launchers.work.mcpServers.plain has no command, so the app can't start it"
        "agent-sandbox.claude-desktop: launchers.work.mcpServers.plian has no command, so the app can't start it; neither programs.mcp.servers nor the sandbox has a server of that name"
        "agent-sandbox.claude-desktop: launchers.work.mcpServers.remote is a remote server (url), and the app starts local ones alone, from their command; switch it off with mcpServers.remote.enabled = false"
      ];
    };
  };
  requestSend = import ./request-send.nix {
    inherit pkgs nixos;
    broker = self.packages.${pkgs.stdenv.hostPlatform.system}.permissions-broker;
    requestSend = self.packages.${pkgs.stdenv.hostPlatform.system}.request-send;
  };
  vmParts = import ./vm {
    inherit pkgs aliceModule dbusProxy;
    paseoModule = self.homeModules.paseo;
    broker = self.packages.${pkgs.stdenv.hostPlatform.system}.permissions-broker;
  };
  # The uplink test runs on machines of its own.
  vmAll = vmParts // {
    uplink = import ./uplink.nix {
      inherit pkgs;
      module = self.nixosModules.agent-sandbox;
    };
  };
  vmChecks = lib.mapAttrs' (part: lib.nameValuePair "vm-${part}") vmAll // {
    vm = pkgs.linkFarm "vm-tests" vmAll;
  };
  vmLoopFull =
    (import ./vm {
      inherit pkgs aliceModule dbusProxy;
      paseoModule = self.homeModules.paseo;
      broker = self.packages.${pkgs.stdenv.hostPlatform.system}.permissions-broker;
      launches = 100;
    }).loop;
in
{
  tests = evalTests // requestSend.tests;
  inherit vmLoopFull;

  checks = vmChecks // {
    inherit (self.packages.${pkgs.stdenv.hostPlatform.system})
      netns-netkit
      sandbox-hooks
      sandbox-uplink
      subid-broker
      dbus-proxy
      permissions-broker
      permissions-window
      request-send
      ;

    # S12. No package build holds the sources of every binary, so this check reads them all.
    host-execs =
      pkgs.runCommand "host-execs-check"
        {
          nativeBuildInputs = [ pkgs.go ];
          src = lib.fileset.toSource {
            root = ../..;
            fileset = lib.fileset.unions [
              ../../go.mod
              ../../go.sum
              ../../cmd
              ../../internal
              ./execsites
            ];
          };
        }
        ''
          export HOME=$TMPDIR GOPROXY=off GOTOOLCHAIN=local
          cd $src
          # The test needs the standard library alone, so nothing is fetched.
          go test ./nix/checks/execsites/
          touch $out
        '';

    state-merge =
      let
        users =
          (system.extendModules { modules = [ { users.users.alice.home = lib.mkForce "/build/alice"; } ]; })
          .config.home-manager.users.alice.agent-sandbox;
      in
      pkgs.runCommand "state-merge-check"
        {
          nativeBuildInputs = [ pkgs.jq ];
          claudeState = users.claude-desktop.build.state;
        }
        ''
          fail() { echo "state-merge: $*" >&2; exit 1; }
          inner() { grep -oP '^readonly COMMAND=\K.*' "$1/bin/$2" | tr -d "'"; }
          cd=$(inner $claudeState claude-desktop-state)
          config=/build/alice/.config/Claude/claude_desktop_config.json
          mkdir -p "''${config%/*}"
          printf '{"a":' >$config
          $cd home 2>err || fail "the step failed: $(<err)"
          [[ $(<$config) == '{"a":' ]] || fail "Claude Desktop's truncated config became: $(<$config)"
          grep -qF "claude-desktop-state: Left $config as it was" err || fail "no warning: $(<err)"
          echo '{"a": 1}' >$config
          $cd home 2>err || fail "the step failed: $(<err)"
          jq -e '.a == 1 and .mcpServers.filesystem != null and .preferences.menuBarEnabled == false' $config >/dev/null ||
            fail "Claude Desktop's config: $(<$config)"
          [[ ! -s err ]] || fail "a warning on a config that merged: $(<err)"
          touch $out
        '';

    timer-calendar =
      let
        units =
          frequency:
          (nixos (enabled // { storeGc.frequency = frequency; }))
          .config.home-manager.users.alice.agent-sandbox.claude-desktop.build.userUnitsDir;
      in
      pkgs.runCommand "timer-calendar-check"
        {
          good = units "Mon *-*-* 04:00";
          failed = pkgs.testers.testBuildFailure (units "weakly");
        }
        ''
          grep -qxF "OnCalendar=Mon *-*-* 04:00" "$good/claude-desktop-store-gc.timer" ||
            { echo "the GC timer: $(<"$good/claude-desktop-store-gc.timer")" >&2; exit 1; }
          grep -qF "claude-desktop-store-gc.timer: OnCalendar=weakly isn't a calendar spec systemd parses" "$failed/testBuildFailure.log" ||
            { echo "the user units built with OnCalendar=weakly: $(<"$failed/testBuildFailure.log")" >&2; exit 1; }
          touch $out
        '';

    # nix-unit evaluates the flake again inside the build, which can't fetch, so every input, nested ones too, comes
    # from the store.
    claude-desktop-eval =
      let
        overrides =
          prefix: inputs':
          lib.concatLists (
            lib.mapAttrsToList (
              name: input:
              [
                "--override-input"
                "${prefix}${name}"
                "${input}"
              ]
              ++ overrides "${prefix}${name}/" (input.inputs or { })
            ) inputs'
          );
      in
      pkgs.runCommand "claude-desktop-eval" { nativeBuildInputs = [ pkgs.nix-unit ]; } ''
        export HOME=$PWD
        unset NIX_STORE
        export NIX_STORE_DIR=${builtins.storeDir} NIX_REMOTE=$HOME/storedata
        # nix gives its evaluator this stack and nix-unit doesn't; 8 MiB overflows.
        ulimit -s 61440
        nix-unit --extra-experimental-features flakes ${
          lib.escapeShellArgs (overrides "" (removeAttrs inputs [ "self" ]))
        } --flake ${self}#tests.${pkgs.stdenv.hostPlatform.system}
        touch $out
      '';

    # The patched asar and the scripts check themselves while they build.
    claude-desktop =
      pkgs.runCommand "claude-desktop-check"
        {
          nativeBuildInputs = [
            pkgs.jq
            pkgs.nodejs
            pkgs.util-linux
          ];
          closure = pkgs.closureInfo { rootPaths = [ sandboxed ]; };
          workClosure = pkgs.closureInfo { rootPaths = [ work ]; };
          inherit work;
          customClosure = pkgs.closureInfo { rootPaths = [ customDoc ]; };
          inherit asarPatch appPidStubbed;
          prelude = system.config.home-manager.users.alice.agent-sandbox.claude-desktop.build.wrapperPrelude;
        }
        ''
          paths=$closure/store-paths
          doc=$(grep -- '-sandbox-environment\.md$' "$paths")
          [[ $(head -n 5 "$doc") == $'---\nenvironment: bwrap\n---\n\n# Your environment' ]] || { echo "$doc doesn't open with the front matter and the module's environment.md" >&2; exit 1; }
          grep -qxF '## The Claude Desktop sandbox' "$doc" || { echo "$doc lacks the module's environment.md" >&2; exit 1; }
          grep -qxF '## Nix' "$doc" || { echo "$doc lacks the sections memo would load" >&2; exit 1; }
          ! grep -qF '<!-- memo' "$doc" || { echo "$doc keeps the memo markers" >&2; exit 1; }
          ! grep -q '^@' "$doc" || { echo "$doc imports a file" >&2; exit 1; }
          custom=$(grep -- '-sandbox-environment\.md$' "$customClosure/store-paths")
          [[ $(sed -n 5p "$custom") == custom ]] || { echo "$custom doesn't hold environmentFile" >&2; exit 1; }
          for line in \
            '- `/srv/project` (rw, MCP)' \
            '- `/srv/docs` (ro, MCP)' \
            '- `/home/alice/.claude` (rw, MCP, from `/srv/claude`)' \
            '- `/nix` (rw, from `claude-desktop/nix` in the state root)' \
            '- `/nix/store` (rw, from `claude-desktop/nix/store` in the state root)' \
            '- `/tmp/claude-<uid>` (rw, from `/tmp/agent-sandbox-alice-claude-desktop`)' \
            '- `/dev/kvm` (dev, if present)' \
            '- `/dev/nvidiactl` (dev, if present)' \
            '## Features' \
            '- `/dev/nvidia0` (dev, if present)' \
            '- `gpu`: /dev/dri and the host'"'"'s graphics drivers, and NVIDIA'"'"'s device nodes where they exist. Exposes the ioctl interfaces of the host'"'"'s GPU drivers: a driver bug is a way out of the sandbox.' \
            '- `kvm`: /dev/kvm, for VMs and NixOS tests in the sandbox. Exposes the KVM interface of the host kernel: a KVM bug is a way out of the sandbox.' \
            '- `notifications`: Notifications on the host desktop, through the notification portal on the session bus. A process in the sandbox chooses what a notification contains, and the host notification server may fetch what it refers to. That is a way to send data out, even with the network off.' \
            '- `open-uri`: Links open in the host browser, through the OpenURI portal on the session bus. A process in the sandbox chooses the URI, and the host fetches it. That is a way to send data out, even with the network off.' \
            '`/srv/bin`, then the packages'; do
            grep -qxF -- "$line" "$doc" || { echo "environment.md lacks: $line" >&2; exit 1; }
          done
          for d in /dev/kvm /dev/nvidiactl; do
            (( $(grep -cF "\`$d\`" "$doc") == 1 )) || { echo "environment.md lists $d twice" >&2; exit 1; }
          done
          ! grep -F /srv/hidden "$doc" || { echo "environment.md lists the non-MCP ro bind" >&2; exit 1; }
          grep -qE '^coreutils, .*, nix, systemd\.$' "$doc" || { echo "environment.md lacks the PATH packages" >&2; exit 1; }

          configs=$(grep -E -- '-nixpak-config\.json$' "$paths") || { echo "no nixpak launcher config" >&2; exit 1; }
          for c in $configs; do
            exe=$(jq -er '.dbusProxy.exe' "$c") || { echo "$c starts no D-Bus proxy" >&2; exit 1; }
            # The wrapper of the module, under the name of xdg-dbus-proxy.
            inner=$(grep -oE '/nix/store/[^ ]+-xdg-dbus-proxy/bin/xdg-dbus-proxy' "$exe") || { echo "$exe runs no proxy wrapper" >&2; exit 1; }
            grep -qF -- '--identifier=dbus-proxy -- ${dbusProxy}/bin/dbus-proxy "$@"' "$inner" ||
              { echo "$inner doesn't run ${dbusProxy} through systemd-cat" >&2; exit 1; }
          done
          ! grep -qxF -- "${pkgs.xdg-dbus-proxy}" "$paths" || { echo "xdg-dbus-proxy is in the closure" >&2; exit 1; }
          # A Go binary keeps the names of its functions, stripped too.
          for c in "$paths" "$workClosure/store-paths"; do
            nl=$(grep -E -- '-nixpak-launcher-[^/]*$' "$c")
            [[ $(wc -l <<<"$nl") == 1 ]] || { echo "nixpak launchers in the closure: $nl" >&2; exit 1; }
            grep -qaF 'main.(*ChildReaper).Start' "$nl/bin/launcher" || { echo "$nl is nixpak's launcher without the reaper patch" >&2; exit 1; }
          done

          # An asar stores its files as they are, so grep reads the code.
          asar=$(grep -- '-claude-desktop-app\.asar$' "$paths")
          ! grep -qaE '\(\)==="gnome"\|\|[A-Za-z0-9_$.]+\.shouldUseDarkColors\?"TrayIconLinux-Dark\.png"' "$asar" ||
            { echo "the asar picks the white tray icon on GNOME" >&2; exit 1; }
          grep -qaE '[A-Za-z0-9_$]\.shouldUseDarkColors\?"TrayIconLinux-Dark\.png":"TrayIconLinux\.png"' "$asar" ||
            { echo "the asar lost the tray icon's colour scheme check" >&2; exit 1; }

          appPid=$(grep -- '-claude-desktop-app-pid$' "$paths")/bin/claude-desktop-app-pid
          ! ran=$(unshare --user --map-user=1000 "$appPid" echo started 2>&1) && [[ $ran == *"isn't read-only"* ]] ||
            { echo "app-pid.sh runs with a writable /: $ran" >&2; exit 1; }
          roRoot=(sh -c 'mount -o remount,bind,ro / && exec "$@"' sh)
          # Every capability ambient but none over the pid ns of the build: app-pid.sh can't set the pid, and must
          # still drop them.
          caps=$(unshare --user --map-user=1000 --keep-caps --mount "''${roRoot[@]}" "$appPid" grep -E '^Cap(Eff|Amb):' /proc/self/status)
          [[ $(grep -c ':\s*0*$' <<<"$caps") == 2 ]] || { echo "the app keeps capabilities: $caps" >&2; exit 1; }
          # In a pid ns that user namespace owns, it sets the pid, which the app keeps through the execs into its scope
          # and its journal stream. Neither the app nor $PPID, the shell that waits for it, keeps a capability (L4), the
          # app gets none of the variables of those execs, the last of its output is read after it ends, and its exit
          # status is the sandbox's. Without the private socket of a manager the shell waits 5 s for it.
          # Under the daemon the builder can't write to the root of the build, so /run and /sys/fs/cgroup go on a root of
          # tmpfs that binds the rest of it.
          setup=(sh -c 'mount -t tmpfs none /tmp && cd /tmp &&
            for d in /*/; do [ "$d" = /tmp/ ] || { mkdir ".$d" && mount --rbind "$d" ".$d"; } || exit; done &&
            mkdir -m 1777 tmp && mkdir -p old run sys/fs/cgroup && mount -t tmpfs none run && mount -t tmpfs none sys/fs/cgroup &&
            mkdir run/user && pivot_root . old && umount -n -l old && rmdir old && mount -o remount,bind,ro / && exec "$@"' sh)
          got=$(XDG_RUNTIME_DIR=/run/user unshare --user --map-user=1000 --map-group=100 --keep-caps --pid --fork --mount --mount-proc \
            "''${setup[@]}" "$appPidStubbed/bin/app-pid" bash -c 'echo "pid $$"; env | grep -E "^(INVOCATION_ID|JOURNAL_STREAM)=";
              grep -HE "^Cap(Inh|Prm|Eff|Amb):" /proc/self/status "/proc/$PPID/status"; exit 3' 2>&1) && status=0 || status=$?
          [[ $(head -n1 <<<"$got") == "pid 100" ]] || { echo "the app isn't at its pid: $got" >&2; exit 1; }
          ! grep -qE '^(INVOCATION_ID|JOURNAL_STREAM)=' <<<"$got" || { echo "the app gets the variables of systemd: $got" >&2; exit 1; }
          [[ $(grep -c "^/proc/1/status:Cap" <<<"$got") == 4 && $(grep -c ':\s*0*$' <<<"$got") == 8 ]] ||
            { echo "the app or the script that waits for it keeps capabilities: $got" >&2; exit 1; }
          [[ $(tail -n1 <<<"$got") == caught-up && $status == 3 ]] ||
            { echo "no catch-up after the app, or not its exit status ($status): $got" >&2; exit 1; }

          args=$(grep -- '-bwrap-args\.json$' "$paths")
          has() { jq -e '. as $a | $ARGS.positional as $p | any(range(length); $a[.:. + ($p | length)] == $p)' --args -- "$@" <"$args" >/dev/null; }
          need() { has "$@" || { echo "bwrap args lack: $*" >&2; exit 1; }; }
          need --unshare-net
          # nixpak adds it with bubblewrap.network on and pasta off, and it wins over --unshare-net.
          ! has --share-net || { echo "bwrap args share the host's network" >&2; exit 1; }
          need --bind-try /home/alice/.local/share/agent-sandbox/claude-desktop/nix /nix
          # The store is bound on its own after /nix, so the sandbox can't rename it.
          need --bind-try /home/alice/.local/share/agent-sandbox/claude-desktop/nix/store /nix/store
          jq -e 'index("/nix") < index("/nix/store")' "$args" >/dev/null || { echo "bwrap args bind /nix/store before /nix" >&2; exit 1; }
          need --dev-bind-try /dev/dri /dev/dri
          jq -e '. as $a | any(range(length); $a[.] == "--ro-bind-try" and ($a[. + 1] | type == "string" and endswith("-graphics-drivers")) and $a[. + 2] == "/run/opengl-driver")' \
            "$args" >/dev/null || { echo "bwrap args lack the graphics drivers at /run/opengl-driver" >&2; exit 1; }
          # The link in /etc/egl resolves to the drivers in the sandbox.
          egl=$(jq -r '. as $a | range(length) | select($a[.] == "--ro-bind-try" and $a[. + 2] == "/etc/egl") | $a[. + 1]' "$args")
          [[ $egl == /nix/store/*-etc/egl ]] || { echo "bwrap args lack /etc/egl from the store: $egl" >&2; exit 1; }
          [[ $(readlink "$egl/egl_external_platform.d") == /run/opengl-driver/share/egl/egl_external_platform.d/ ]] ||
            { echo "$egl/egl_external_platform.d doesn't link to /run/opengl-driver" >&2; exit 1; }
          ! has --tmpfs /tmp || { echo "bwrap args mount a tmpfs at /tmp" >&2; exit 1; }

          mounts=$(grep -- '-claude-desktop-mounts\.json$' "$paths")
          # type, ro or rw, source (empty for none), destination, missing
          attached() {
            jq -e --arg t "$1" --arg w "$2" --arg s "$3" --arg d "$4" --arg m "''${5:-}" \
              '[.mounts[] | select(.dest == $d)] == [{type: $t, rw: ($w == "rw"), dest: $d} + if $s == "" then {} else {source: $s} end
                + if $m == "" then {} else {missing: $m} end]' "$mounts" >/dev/null ||
              { echo "the mount list lacks $*: $(jq -c --arg d "$4" '.mounts[] | select(.dest == $d)' "$mounts")" >&2; exit 1; }
            ! has "$4" || { echo "bwrap args mount $4" >&2; exit 1; }
          }
          attached bind rw /home/alice/.local/share/agent-sandbox/claude-desktop/home /home/alice
          attached bind rw /srv/project /srv/project
          attached bind ro /srv/docs /srv/docs
          attached bind ro /srv/hidden /srv/hidden
          attached bind rw /srv/claude /home/alice/.claude
          attached sysfs ro "" /sys
          attached tmpfs rw "" /tmp
          for f in passwd group machine-id; do
            attached bind ro /home/alice/.local/share/agent-sandbox/claude-desktop/etc/$f /etc/$f
          done
          for f in hostname hosts; do
            src=$(jq -r --arg d /etc/$f '.mounts[] | select(.dest == $d and .type == "bind" and .rw == false) | .source' "$mounts")
            [[ $src == /nix/store/*-claude-desktop-$f ]] || { echo "the mount list lacks /etc/$f from the store: $src" >&2; exit 1; }
            declare "$f=$src"
          done
          [[ $(<"$hostname") == claude-desktop ]] || { echo "$hostname doesn't hold the name of the sandbox" >&2; exit 1; }
          grep -qx '127.0.0.2 claude-desktop' "$hosts" || { echo "$hosts doesn't name the sandbox" >&2; exit 1; }
          for d in /dev/kvm /dev/nvidiactl /dev/nvidia0 /dev/nvidia-modeset; do
            attached bind rw "$d" "$d" skip
          done
          # subid-broker fills in the uid.
          attached bind rw /tmp/agent-sandbox-alice-claude-desktop '/tmp/claude-{uid}' create
          ! grep -qF -- /tmp/claude- "$args" || { echo "bwrap args mount the scratchpad" >&2; exit 1; }
          workMounts=$(grep -- '-claude-desktop-work-mounts\.json$' "$workClosure/store-paths")
          jq -e '[.mounts[] | select(.dest == "/tmp/claude-{uid}") | .source] == ["/tmp/agent-sandbox-alice-claude-desktop-work"]' \
            "$workMounts" >/dev/null || { echo "work shares the scratchpad of another launcher" >&2; exit 1; }
          dir=$(jq -r '.mounts | to_entries[] | select(.value.dest == "/etc/agent-sandbox-test") | "\(.key) \(.value.type) \(.value.rw) \(.value.source)"' "$mounts")
          file=$(jq -r '.mounts | to_entries[] | select(.value.dest == "/etc/agent-sandbox-test/hello") | "\(.key) \(.value.type) \(.value.rw) \(.value.source)"' "$mounts")
          [[ $dir == *" bind false /nix/store/"*-other ]] || { echo "the mount list lacks the directory: $dir" >&2; exit 1; }
          [[ $file == *" bind false /nix/store/"*-hello ]] || { echo "the mount list lacks the file: $file" >&2; exit 1; }
          (( ''${dir%% *} < ''${file%% *} )) || { echo "the file comes before its directory" >&2; exit 1; }
          hello=$(<"''${file##* }")
          [[ $hello == ${lib.getExe pkgs.hello} ]] || { echo "the file holds $hello" >&2; exit 1; }
          grep -qxF -- "${pkgs.hello}" "$paths" || { echo "what the file references is not in the closure" >&2; exit 1; }
          ! grep -qF /srv/off "$mounts" || { echo "the mount list holds the disabled file" >&2; exit 1; }
          jq -e '.stateRoot == "/home/alice/.local/share/agent-sandbox" and .runtimeDir == "agent-sandbox"
            and .stateDir == "/home/alice/.local/share/agent-sandbox/claude-desktop"' \
            "$mounts" >/dev/null || { echo "the mount list lacks what its sources are checked against" >&2; exit 1; }
          fhs=$(grep -P -- '-claude-desktop-[^/]+-bwrap$' "$paths")
          ! grep -qP -- '--remount-ro /\s*\\?$|/etc/agent-sandbox-test' "$fhs" ||
            { echo "the FHS env's bwrap mounts the files or remounts /" >&2; exit 1; }
          grep -qxP -- '\s*--chdir /home/alice' "$fhs" && ! grep -qF -- '--chdir "$(pwd)"' "$fhs" ||
            { echo "the FHS env's bwrap doesn't start the app in its home" >&2; exit 1; }
          host=$(grep -rlF -- '--mode=subid' $(grep -- '-bwrap$' "$paths"))
          grep -qF -- "--mounts=$mounts" $host ||
            { echo "nixpak's bwrap doesn't hand subid-broker the mount list" >&2; exit 1; }

          [[ $(ls $work/bin) == claude-desktop-work ]] || { echo "work has more than its wrapper: $(ls $work/bin)" >&2; exit 1; }
          configOf() {
            local w
            w=$(readlink -f "$1")
            grep -qF '${
              lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.launcher
            } start --config=' "$w" ||
              { echo "$1 doesn't run the launcher" >&2; exit 1; }
            grep -oP -- '--config=\K/nix/store/\S+\.json' "$w"
          }
          wcfg=$(configOf $work/bin/claude-desktop-work)
          dcfg0=$(configOf ${sandboxed}/bin/claude-desktop)
          jq -e '.appId == "com.anthropic.Claude.work" and .sandbox == "claude-desktop-work" and .app == "Claude"
            and .homeDirs == ["/home/alice/.local/share/agent-sandbox/claude-desktop-work/home"]
            and .storeRootsLink == "claude-desktop-work-store-roots" and .slice == "claude\\x2ddesktop\\x2dwork.slice"
            and .unit == "claude-desktop-work-app.service" and (.nixpakLauncher | test("^/nix/store/[^/]+-nixpak-"))
            and .ready == "agent-sandbox: ready" and .relaunch == 75 and (.splash[0] | endswith("/bin/sandbox-splash"))
            and .splash[1] == "--title=Claude (work)"' "$wcfg" >/dev/null || { echo "work's launcher config: $(<"$wcfg")" >&2; exit 1; }
          jq -e '.slice == "claude\\x2ddesktop.slice" and .sandbox == "claude-desktop" and .permissions == null
            and any(.splash[]; test("^--agent-logo=/nix/store/.+/share/icons/hicolor/256x256/apps/claude-desktop\\.png$"))
            and any(.splash[]; test("^--logo=/nix/store/[^/]+-orbit-landskab-farve\\.svg$"))
            and any(.splash[]; test("^--logo-dark=/nix/store/[^/]+-orbit-landskab-farve-negativ\\.svg$"))' \
            "$dcfg0" >/dev/null || { echo "the default launcher's config: $(<"$dcfg0")" >&2; exit 1; }
          grep -qaF '!w.isVisible()||(d=!0,o("agent-sandbox: ready"+String.fromCharCode(10)))};require("electron").app.on("browser-window-created"' "$asar" ||
            { echo "the asar lacks the ready line" >&2; exit 1; }
          relaunch=$(grep -aoP '\(\(\)=>\{const a=require\("electron"\)\.app;let f=!1;a\.relaunch=.*?\}\)\(\);' "$asar") ||
            { echo "the asar lacks the relaunch hook" >&2; exit 1; }
          HOOK=$relaunch node -e '
            const {EventEmitter} = require("events"), assert = require("assert");
            const app = new EventEmitter(), exits = [];
            app.exit = (c) => exits.push(c);
            app.relaunch = () => { throw new Error("Electron relaunched") };
            new Function("require", process.env.HOOK)(() => ({app}));
            app.emit("quit");
            assert.deepStrictEqual(exits, [], "exited before a relaunch");
            assert.strictEqual(app.relaunch({args: ["--x"]}), true);
            assert.strictEqual(app.relaunch(), true);
            app.exit(0);
            app.emit("quit");
            assert.deepStrictEqual(exits, [0, 75], "the quit event after a relaunch");
          ' || { echo "the relaunch hook does not exit with the relaunch status" >&2; exit 1; }
          units=$(grep -- '-claude-desktop-user-units$' "$paths")
          for u in timers.target.wants/claude-desktop-store-gc.timer \
            paths.target.wants/claude-desktop-store-gc.path default.target \
            agent-sandbox-test.service timers.target.wants/agent-sandbox-test.timer; do
            [[ -e $units/$u ]] || { echo "the user units lack $u: $(ls -R "$units")" >&2; exit 1; }
          done
          [[ -z $(ls -A "$units/sockets.target.wants") ]] || { echo "the user units want sockets with the journal of the host" >&2; exit 1; }
          workState=$(grep -- '-claude-desktop-work-state-inner$' "$workClosure/store-paths")/bin/claude-desktop-work-state-inner
          for line in \
            "readonly DOT_CLAUDE=/home/alice/.local/share/agent-sandbox/claude-desktop-work/home/.claude" \
            "readonly CONFIG=/home/alice/.local/share/agent-sandbox/claude-desktop-work/home/.config/Claude/claude_desktop_config.json"; do
            grep -qxF -- "$line" "$workState" || { echo "work's state script lacks: $line" >&2; exit 1; }
          done
          # The MCP server lists what the sandbox may call. What runs on the host stays out.
          workMcp=$(grep -oP '^readonly MCP_SERVERS=\K\S+' "$workState")
          jq -e '.[0].name == "vm" and .[0].commands.shot.result == "image/png" and (.[0].commands.shot | has("run") or has("consent") | not) and (.[0] | has("consent") | not)' \
            "$(jq -r '.permissions.args[2]' "$workMcp")" >/dev/null || { echo "work's MCP host commands are off" >&2; exit 1; }
          jq -e '.homeDirs == ["/home/alice/.local/share/agent-sandbox/claude-desktop/home", "/srv/claude", "/home/alice/.config/Claude"]' \
            "$dcfg0" >/dev/null || { echo "the default launcher's homeDirs are wrong" >&2; exit 1; }
          # Of the two bwraps, the one of nixpak runs in mode subid and carries --net; the one of the FHS env has none.
          name() {
            local b
            for b in $(grep -- '-bwrap$' "$1"); do
              [[ -x $b/bin/bwrap ]] && grep -q -- '--mode=subid' "$b/bin/bwrap" || continue
              grep -oP -- "'--net=\K[^']*" "$b/bin/bwrap" | jq -r '.name // ""'
            done
          }
          [[ $(name "$paths") == claude-desktop && $(name "$workClosure/store-paths") == claude-desktop-work ]] ||
            { echo "nixpak's bwrap's --net doesn't name each launcher's sandbox" >&2; exit 1; }
          for c in "$paths" "$workClosure/store-paths"; do
            [[ $(for b in $(grep -- '-bwrap$' "$c"); do grep -l -- '--mode=subid' "$b/bin/bwrap" 2>/dev/null; done | wc -l) == 1 ]] ||
              { echo "not one nixpak bwrap in mode subid in $c" >&2; exit 1; }
          done
          doc=$(grep -- '-sandbox-environment\.md$' "$workClosure/store-paths")
          for line in \
            '- `/srv/work` (rw, MCP)' \
            '- `/home/alice` (rw, from `claude-desktop-work/home` in the state root)'; do
            grep -qxF -- "$line" "$doc" || { echo "work's environment.md lacks: $line" >&2; exit 1; }
          done
          ! grep -qF -e /srv/project -e /home/alice/.claude "$doc" || { echo "work's environment.md has the default launcher's binds" >&2; exit 1; }
          # Both follow the network, which work has.
          [[ $(awk '/^## / { on = $0 == "## Features"; next } on && /^- /' "$doc" | grep -oP '^- `\K[^`]+' | paste -sd' ') == "notifications open-uri" ]] ||
            { echo "work's environment.md lists other features than notifications and open-uri" >&2; exit 1; }
          workSource() { jq -er --arg d "$1" '.mounts[] | select(.dest == $d and .type == "bind" and (.rw | not)) | .source' "$workMounts"; }
          [[ $(workSource /etc/agent-sandbox/environment.md) == "$doc" ]]
          store=$(workSource /etc/agent-sandbox/core.memo)
          appStore=$(workSource /etc/agent-sandbox/app.memo)
          for s in "$store" "$appStore"; do
            grep -qxF "$s" "$workClosure/store-paths" || grep -qxF "$(dirname "$s")" "$workClosure/store-paths" || { echo "work's closure lacks $s" >&2; exit 1; }
          done
          for line in '-- nix-store/pragmas --' 'filter=topic=agent-sandbox component=nix environment.container=agent-sandbox' 'topic=agent-sandbox # The agent sandbox: sandboxes for AI agents on NixOS (orbit-online/agent-sandbox), what they let through, what they keep, how they run things'; do
            grep -qxF -- "$line" "$store" || { echo "$store lacks: $line" >&2; exit 1; }
          done
          # memo takes an attribute from the last store that types it, so only the launcher store may type environment.
          ! grep -qxF -e '-- store/values/dynamic --' -e '-- store/values/static --' -e 'environment.container=string' -e 'environment.app=string' "$store" "$appStore" ||
            { echo "a shared store injects or types environment" >&2; exit 1; }
          grep -qxF 'filter=topic=agent-sandbox aspect=build environment.app=claude-desktop' "$appStore" || { echo "$appStore lacks its build memo" >&2; exit 1; }
          launcherStore=$(workSource /etc/agent-sandbox/launcher.memo)
          for line in 'environment.container=string' 'environment.app=string' 'environment.container=agent-sandbox' 'environment.app=claude-desktop' 'filter=topic=agent-sandbox component=filesystem environment.container=agent-sandbox' '- `/srv/work` (rw, MCP)'; do
            grep -qxF -- "$line" "$launcherStore" || { echo "$launcherStore lacks: $line" >&2; exit 1; }
          done
          ! grep -qi -e claude-desktop -e 'claude desktop' -e '@app@' "$store" || { echo "$store names an app" >&2; exit 1; }
          workArgs=$(grep -- '-bwrap-args\.json$' "$workClosure/store-paths")
          jq -e 'any(.[]; . == "/run/permissions")' "$workArgs" >/dev/null &&
            jq -e '. as $a | any(range(length); $a[.] == "--ro-bind-try" and $a[. + 2] == "/run/permissions")' "$workArgs" >/dev/null ||
            { echo "work's bwrap args lack the read-only /run/permissions" >&2; exit 1; }
          ! jq -e 'any(.[]; . == "/run/permissions")' "$args" >/dev/null || { echo "the default launcher binds /run/permissions" >&2; exit 1; }
          ! jq -e 'any(.[]; type == "string" and (. == "/dev/dri" or startswith("/dev/nvidia") or . == "/run/opengl-driver" or . == "/etc/egl"))' "$workArgs" >/dev/null ||
            { echo "work's bwrap args bind the GPU without the gpu feature" >&2; exit 1; }
          ! grep -q -- '-graphics-drivers$' "$workClosure/store-paths" || { echo "work's closure has the graphics drivers" >&2; exit 1; }
          jq -e '.permissions.dir == "claude-desktop-work-permissions" and .permissions.unit == "claude-desktop-work-permissions"' "$wcfg" >/dev/null ||
            { echo "work's launcher config lacks the broker" >&2; exit 1; }
          pcfg=$(jq -r .permissions.config "$wcfg")
          jq -e '.appId == "com.anthropic.Claude.work" and .sandbox == "claude-desktop-work" and .agent == "Claude"
            and .grantDir == "${"$"}{XDG_RUNTIME_DIR}/agent-sandbox/claude-desktop-work-permissions"
            and .controlSocket == "${"$"}{XDG_RUNTIME_DIR}/agent-sandbox/claude-desktop-work-permissions-control.sock"
            and .unit == "claude-desktop-work-permissions.service"
            and .slice == "claude\\x2ddesktop\\x2dwork.slice"
            and .sandboxGrantDir == "/run/permissions"
            and .window[1] == "--app-id=com.anthropic.Claude.work"
            and .window[2] == "${"$"}{XDG_RUNTIME_DIR}/agent-sandbox/claude-desktop-work-permissions-control.sock"
            and .window[3] == "Claude permissions (work)"
            and .stateRoot == "/home/alice/.local/share/agent-sandbox" and .runtimeDir == "agent-sandbox"
            and .stateDir == "/home/alice/.local/share/agent-sandbox/claude-desktop-work" and (has("denied") | not)
            and .folders == [{path: "/srv/notes", rw: false}] and (has("plugins") | not)
            and .sockets == [{name: "agent", description: "an agent", path: "$XDG_RUNTIME_DIR/agent.sock", bounding: {}}]
            and .grants == [{capability: "agent", params: {}}, {capability: "vm", params: {vm: "win11"}},
              {capability: "port", params: {protocol: "tcp", port: 8081}}]
            and .netnsNetkit == "/run/wrappers/bin/netns-netkit"
            and .commands == [{name: "vm", description: "a VM", consent: {title: "use the VM"}, exclusive: false,
              bounding: {vm: {type: "string", description: "the VM"}}, commands: {shot: {description: "a screenshot",
              consent: "Take screenshots", arguments: {}, result: "image/png", timeout: "PT1M", run: ["/srv/shot"]}}}]
            and (.overview.network | startswith("Its own network namespace"))
            and any(.overview.mounts[]; .path == "/home/alice" and .type == "bind" and .src == "/home/alice/.local/share/agent-sandbox/claude-desktop-work/home" and .rw)
            and .overview.devices == [] and (.overview.features | map(.name)) == ["notifications", "open-uri"]
            and (.overview.dbus["org.freedesktop.portal.Desktop"] | (.call | length) == 5 and .broadcast == ["org.freedesktop.portal.Settings.SettingChanged@/org/freedesktop/portal/desktop"]
              and .versions == {"org.freedesktop.portal.FileChooser@/org/freedesktop/portal/desktop": 1} and (has("policy") | not))
            and any(.overview.implicit[]; . == "Sockets: Wayland")
            and all(.overview.implicit[]; startswith("GPU") | not)' "$pcfg" >/dev/null || { echo "work's broker config: $(<"$pcfg")" >&2; exit 1; }
          for a in "$args" "$workArgs"; do
            ! jq -e 'any(.[]; . == "/run/dbus")' "$a" >/dev/null || { echo "$a binds /run/dbus" >&2; exit 1; }
          done
          # nixpak adds --fd=3 at launch.
          for c in "$paths" "$workClosure/store-paths"; do
            a=$(grep -- '-xdg-dbus-proxy-args\.json$' "$c")
            jq -e 'length == 4 and (.[2] | test("^--config=/nix/store/[^/]+-dbus-proxy(-work)?\\.json$")) and .[3] == "--filter"' "$a" >/dev/null ||
              { echo "the proxy's argv: $(<"$a")" >&2; exit 1; }
          done
          dcfg=$(jq -r '.[2] | ltrimstr("--config=")' "$(grep -- '-xdg-dbus-proxy-args\.json$' "$workClosure/store-paths")")
          jq -e 'keys == ["org.freedesktop.portal.Desktop"]' "$dcfg" >/dev/null || { echo "work's D-Bus config: $(<"$dcfg")" >&2; exit 1; }
          jq -e --slurpfile o <(jq .overview.dbus "$pcfg") '. == $o[0]' "$dcfg" >/dev/null ||
            { echo "work's overview doesn't show its D-Bus config" >&2; exit 1; }
          jq -e 'has("dbus") or has("dbusControl") | not' "$pcfg" >/dev/null ||
            { echo "work's broker config has D-Bus capabilities: $(<"$pcfg")" >&2; exit 1; }
          same_id() {
            local pkg=$1 bin=$2 c=$3 id=$4 apps
            jq -e --arg id "$id" '.appId == $id' "$(configOf "$pkg/bin/$bin")" >/dev/null || { echo "$bin's appId isn't $id" >&2; exit 1; }
            grep -qxF "name=$id" "$(grep -- '-flatpak-shim-info$' "$c")" || { echo "$bin's /.flatpak-info doesn't name $id" >&2; exit 1; }
            apps=$(ls "$pkg/share/applications")
            [[ $apps == "$id.desktop" ]] || { echo "$bin's .desktop files: $apps" >&2; exit 1; }
            [[ $(grep '^StartupWMClass=' "$pkg/share/applications/$id.desktop") == "StartupWMClass=$id" ]] ||
              { echo "$bin's StartupWMClass isn't $id" >&2; exit 1; }
            grep -qaF "\"desktopName\": \"$id.desktop\"" "$(grep -- '-claude-desktop-app\.asar$' "$c")" ||
              { echo "$bin's asar lacks the desktopName $id.desktop" >&2; exit 1; }
          }
          [[ $(ls ${sandboxed}/bin) == claude-desktop ]] || { echo "the default launcher's bin: $(ls ${sandboxed}/bin)" >&2; exit 1; }
          [[ -e ${sandboxed}/share/icons/hicolor/256x256/apps/claude-desktop.png ]] || { echo "the default launcher lacks the icons" >&2; exit 1; }
          [[ ! -e $work/share/icons ]] || { echo "work installs the icons" >&2; exit 1; }
          same_id ${sandboxed} claude-desktop "$paths" com.anthropic.Claude
          same_id $work claude-desktop-work "$workClosure/store-paths" com.anthropic.Claude.work
          d=${sandboxed}/share/applications/com.anthropic.Claude.desktop
          for line in 'Name=Claude' 'Exec=claude-desktop %U' 'Name=New chat' 'Name=New shell'; do
            grep -qxF -- "$line" "$d" || { echo "$d lacks: $line" >&2; exit 1; }
          done
          grep -qx 'MimeType=x-scheme-handler/claude;x-scheme-handler/agent;' "$d" ||
            { echo "$d lacks the claude:// or agent:// handler" >&2; exit 1; }
          got=$(bash -c "$prelude"'
          printf "%s\n" "$@"' _ 'agent://new?q=a%20b&x=1' 'agent://new/?q=c' 'agent://other?q=d' claude://claude.ai/new --shell)
          [[ $got == $'claude://code/new?q=a%20b&x=1\nclaude://code/new?q=c\nagent://other?q=d\nclaude://claude.ai/new\n--shell' ]] ||
            { echo "the prelude gave: $got" >&2; exit 1; }
          ! grep -q '^Name=Permissions$' "$d" || { echo "the default launcher has the Permissions action" >&2; exit 1; }
          grep -qx 'Exec=/nix/store/[^ ]*/bin/xdg-terminal-exec claude-desktop --shell' "$d" ||
            { echo "$d's shell action doesn't run claude-desktop by name" >&2; exit 1; }
          ! grep -q '^Exec=/nix/store/[^ ]*/bin/claude-desktop' "$d" || { echo "$d runs a store path" >&2; exit 1; }
          d=$work/share/applications/com.anthropic.Claude.work.desktop
          for line in 'Name=Claude (work)' 'Exec=claude-desktop-work %U' 'Exec=claude-desktop-work claude://claude.ai/new' 'Name=New shell' 'Name=Permissions' 'Exec=claude-desktop-work --permissions'; do
            grep -qxF -- "$line" "$d" || { echo "$d lacks: $line" >&2; exit 1; }
          done
          ! grep -q -e '^MimeType=' -e '^Exec=claude-desktop ' "$d" || { echo "$d keeps the claude:// handler or the default Exec" >&2; exit 1; }
          grep -qx 'Exec=/nix/store/[^ ]*/bin/xdg-terminal-exec claude-desktop-work --shell' "$d" ||
            { echo "$d's shell action doesn't run claude-desktop-work by name" >&2; exit 1; }
          ! grep -q '^Exec=/nix/store/[^ ]*/bin/claude-desktop' "$d" || { echo "$d runs a store path" >&2; exit 1; }
          touch $out
        '';

    request-send-module = requestSend.check;

    stand-in =
      let
        sys = withStandInCfg { } {
          agent-sandbox.stand-in.launchers = {
            work.permissions = {
              broker.enable = true;
              network.uplink.enable = false;
            };
            offline.permissions.network.enable = false;
            offline.features.notifications.enable = true;
          };
        };
        si = sys.config.home-manager.users.alice.agent-sandbox.stand-in;
      in
      pkgs.runCommand "stand-in-check"
        {
          default = si.build.package;
          work = si.launchers.work.build.package;
          doc = si.build.environment.doc;
          file = si.build.environment.file;
          workFile = si.launchers.work.build.environment.file;
          workStore = si.launchers.work.build.environment.store;
          offlineFile = si.launchers.offline.build.environment.file;
          offlineStore = si.launchers.offline.build.environment.store;
          coreStore = ../home/sandbox/environment.memo;
          appStore = "${dirOf si.build.environment.file}/environment.memo";
          mounts = si.build.mounts;
          units = si.build.userUnitsDir;
        }
        ''
          [[ $(ls $default/bin) == stand-in && $(ls $work/bin) == stand-in-work ]] ||
            { echo "bin: $(ls $default/bin) $(ls $work/bin)" >&2; exit 1; }
          grep -A1 -xF 'set -- --prelude "$@"' $default/bin/stand-in | grep -q '^exec .* start --config=' ||
            { echo "the wrapper doesn't run the prelude ahead of the launcher: $(<$default/bin/stand-in)" >&2; exit 1; }
          [[ $(ls $default/share/applications) == org.example.StandIn.desktop ]] ||
            { echo "the default launcher's .desktop files: $(ls $default/share/applications)" >&2; exit 1; }
          [[ $(ls $work/share/applications) == org.example.StandIn.work.desktop ]] ||
            { echo "work's .desktop files: $(ls $work/share/applications)" >&2; exit 1; }
          [[ -e $default/share/icons/hicolor/256x256/apps/standin.svg && ! -e $work/share/icons ]] ||
            { echo "the icons are off" >&2; exit 1; }
          d=$default/share/applications/org.example.StandIn.desktop
          for line in Name=Stand-in 'Exec=stand-in %U' Icon=standin StartupWMClass=org.example.StandIn 'Actions=Other;Shell;' \
            'Exec=stand-in --other' 'Name=Other' 'Name=New shell'; do
            grep -qxF -- "$line" "$d" || { echo "$d lacks: $line" >&2; exit 1; }
          done
          ! grep -q -e '^Exec=standin' -e '^MimeType=' "$d" || { echo "$d runs the app itself or handles a type" >&2; exit 1; }
          d=$work/share/applications/org.example.StandIn.work.desktop
          for line in 'Name=Stand-in (work)' 'Exec=stand-in-work %U' 'Exec=stand-in-work --other' StartupWMClass=org.example.StandIn.work; do
            grep -qxF -- "$line" "$d" || { echo "$d lacks: $line" >&2; exit 1; }
          done
          grep -qF 'capability.ports=true' "$workStore"
          grep -qF 'capability.netkit=false' "$offlineStore"
          grep -qF 'For `.local` names' "$file"
          grep -qF '`xdg-open` opens links' "$file"
          grep -qF 'Only the host user can open connections' "$workFile"
          grep -qF 'The host reaches a port' "$workFile"
          grep -qF '`ip link` shows loopback' "$offlineFile"
          grep -qF '`notify-send` sends notifications' "$offlineFile"
          if grep -F -e 'For `.local` names' -e '`xdg-open` opens links' "$workFile" "$offlineFile" ||
             grep -F -e 'Only the host user can open connections' -e 'The host reaches a port' "$file" "$offlineFile" ||
             grep -F -e '`notify-send` sends notifications' -e '`ip link` shows loopback' "$workFile"; then
            echo "environment.md describes a capability the launcher lacks" >&2
            exit 1
          fi
          diff <(sed 1,4d $doc | head -n "$(wc -l <$file)") $file || { echo "$doc doesn't hold $file" >&2; exit 1; }
          for line in '# Your environment' '## The stand-in' '`.stand-in` in the home.' \
            'Never widen the sandbox (binds, D-Bus rules, sockets, env, tokens) without'; do
            grep -qxF -- "$line" "$file" || { echo "$file lacks: $line" >&2; exit 1; }
          done
          grep -qxF '## Stand-in notes' "$file" && grep -qxF '## Home' "$file" || { echo "$file lacks the sections that load by topic" >&2; exit 1; }
          [[ $(grep -m1 '^## ' "$file") == '## The stand-in' ]] || { echo "$file doesn't open with the stand-in's start memo" >&2; exit 1; }
          ! grep -qi -e claude-desktop -e 'claude desktop' "$file" || { echo "$file names Claude Desktop" >&2; exit 1; }
          (( $(cat $coreStore $appStore | grep -cxF -- '-- home-survives/pragmas --') == 1 )) || { echo "Home isn't in one store" >&2; exit 1; }
          grep -qxF -- '-- home-survives/pragmas --' $coreStore || { echo "the core's store lacks Home" >&2; exit 1; }
          grep -qxF -- '-- stand-in-notes/pragmas --' $appStore || { echo "the stand-in's store lacks its notes" >&2; exit 1; }
          [[ $(grep -c '/pragmas --$' $appStore) == 2 ]] || { echo "the stand-in's store holds more than its own two memos" >&2; exit 1; }
          grep -qxF 'topic=stand-in # The stand-in app' $appStore || { echo "the stand-in's store lacks its doc" >&2; exit 1; }
          ! grep -qi -e claude-desktop -e 'claude desktop' -e stand-in $coreStore || { echo "the core's store names an app" >&2; exit 1; }
          ! grep -qi -e scratchpad -e 'claude code' -e /tmp/claude $coreStore $file $mounts || { echo "the core keeps Claude Code's scratchpad" >&2; exit 1; }
          ! ls -R $units | grep -q scratchpad || { echo "the user units prune scratchpads: $(ls -R $units)" >&2; exit 1; }
          touch $out
        '';

    paseo =
      let
        work = paseo.launchers.work;
        vars = paseo.build.stateVars;
        inBuild =
          (paseoSystem.extendModules { modules = [ { users.users.alice.home = lib.mkForce "/build/alice"; } ]; })
          .config.home-manager.users.alice.agent-sandbox.paseo;
      in
      pkgs.runCommand "paseo-check"
        {
          nativeBuildInputs = [
            pkgs.jq
            pkgs.nodejs
            pkgs.gawk
            pkgs.python3
          ];
          default = paseo.build.package;
          workPkg = work.build.package;
          root = paseo.build.appRoot;
          workRoot = work.build.appRoot;
          app = paseo.build.app;
          appClosure = pkgs.closureInfo { rootPaths = [ paseo.build.app ]; };
          state = paseo.build.state;
          stateClosure = pkgs.closureInfo { rootPaths = [ paseo.build.state ]; };
          doc = paseo.build.environment.doc;
          file = paseo.build.environment.file;
          paseoPkg = paseo.package;
          paseoVersion = paseo.package.version;
          appRootTest = ./paseo-app-root.js;
          DEFAULTS = ../home/paseo/config-defaults.json;
          SERVERS = vars.MCP_SERVERS;
          PLUGINS = vars.PLUGINS;
          SETTINGS = vars.PASEO_SETTINGS;
          codexConfig = paseo.files."/etc/codex/config.toml".source;
          codexDocOff =
            (withPaseo { environmentDoc = false; })
            .config.home-manager.users.alice.agent-sandbox.paseo.files."/etc/codex/config.toml".source;
          opencodeMain = paseo.files."/etc/opencode/opencode.json".source;
          opencodeConfig =
            (withPaseoCfg
              {
                permissions.broker.enable = true;
                instructions = "Run memo.\n";
              }
              {
                programs.mcp = {
                  enable = true;
                  servers.plain = {
                    command = "/srv/bin/plain";
                    args = [ "x" ];
                    env.A = "1";
                  };
                };
              }
            ).config.home-manager.users.alice.agent-sandbox.paseo.files."/etc/opencode/opencode.json".source;
          codexSettings =
            (withPaseo {
              codex.settings = {
                analytics.enabled = false;
                check_for_update_on_startup = false;
              };
            }).config.home-manager.users.alice.agent-sandbox.paseo.files."/etc/codex/config.toml".source;
          codexInstructions =
            (paseoSystem.extendModules {
              modules = [ { home-manager.users.alice.agent-sandbox.paseo.instructions = "Run memo.\n"; } ];
            }).config.home-manager.users.alice.agent-sandbox.paseo.files."/etc/codex/config.toml".source;
          codexInstructionsOnly =
            (withPaseo {
              instructions = "Run memo.\n";
              environmentDoc = false;
            }).config.home-manager.users.alice.agent-sandbox.paseo.files."/etc/codex/config.toml".source;
          mounts = paseo.build.mounts;
          prelude = paseo.build.wrapperPrelude;
          buildState = inBuild.build.state;
          homeTest = ./paseo-home.sh;
          upstreamConfig = "${inputs.paseo}/packages/server/src/server/persisted-config.ts";
          upstreamLayout = "${inputs.paseo}/packages/server/src/server/daemon-config-layout.ts";
        }
        ''
          fail() { echo "paseo: $*" >&2; exit 1; }
          jq -e '. == {name: "paseo-sandbox", version: env.paseoVersion, main: "index.js", desktopName: "sh.paseo.Paseo.desktop"}' \
            $root/package.json >/dev/null || fail "the app root's package.json: $(<$root/package.json)"
          jq -e '.desktopName == "sh.paseo.Paseo.work.desktop"' $workRoot/package.json >/dev/null || fail "work's desktopName"
          main=$(grep -oP '^require\("\K[^"]+(?="\);$)' $root/index.js) || fail "index.js requires no main.js"
          [[ $main == $paseoPkg/share/paseo-desktop/packages/desktop/dist/main.js && -f $main ]] || fail "index.js requires $main"
          mkdir approot
          sed "s|^require(\"$main\");$|require(\"./stub-main.js\");|" $root/index.js >approot/index.js
          cat >approot/stub-main.js <<'EOF'
          const { app } = require("electron");
          app.setDesktopName("Paseo.desktop");
          app.on("second-instance", (_e, argv, cwd) => { global.secondArgv = argv; global.secondCwd = cwd; });
          global.stubMainLoaded = true;
          global.mainArgv = process.argv.slice();
          EOF
          node $appRootTest approot

          init=$(grep -- '-paseo-init$' $appClosure/store-paths)
          grep -qF "$paseoPkg/libexec/paseo-desktop/paseo-electron $root --no-sandbox" $init || fail "$init doesn't run the app root"
          grep -qF -- "--symlink /etc/agent-sandbox/environment.md /etc/claude/environment.md" $app/bin/paseo || fail "no link at /etc/claude/environment.md"
          attached() { jq -er --arg d "$1" '.mounts[] | select(.dest == $d and .type == "bind" and (.rw | not)) | .source' $mounts; }
          [[ $(attached /etc/agent-sandbox/environment.md) == "$doc" ]] || fail "missing environment doc"
          claudeMd=$(attached /etc/claude-code/CLAUDE.md) || fail "no /etc/claude-code/CLAUDE.md"
          [[ $(<$claudeMd) == '@/etc/agent-sandbox/environment.md' ]] || fail "$claudeMd: $(<$claudeMd)"
          diff <(sed 1,4d $doc | head -n "$(wc -l <$file)") $file || fail "$doc doesn't hold $file"
          for line in '# Your environment' '## The Paseo sandbox' '## Paseo' 'launcher with a state dir of its own in the state root,' \
            '`.local/share/agent-sandbox` in the home of the user on the host: `paseo`'; do
            grep -qxF -- "$line" $file || fail "$file lacks: $line"
          done
          ! grep -qi 'claude desktop' $file || fail "$file names Claude Desktop"

          [[ $(ls $default/bin) == paseo && $(ls $workPkg/bin) == paseo-work ]] || fail "bin: $(ls $default/bin) $(ls $workPkg/bin)"
          d=$default/share/applications/sh.paseo.Paseo.desktop
          for line in Name=Paseo 'Exec=paseo %U' StartupWMClass=sh.paseo.Paseo 'MimeType=x-scheme-handler/paseo;x-scheme-handler/agent;' Icon=paseo-desktop \
            'Actions=Shell;Permissions;' Categories=Development; do
            grep -qxF -- "$line" $d || fail "$d lacks: $line"
          done
          [[ -e $default/share/icons/hicolor/512x512/apps/paseo-desktop.png ]] || fail "the default launcher lacks the icon"
          d=$workPkg/share/applications/sh.paseo.Paseo.work.desktop
          for line in 'Name=Paseo (work)' 'Exec=paseo-work %U' StartupWMClass=sh.paseo.Paseo.work 'Actions=Shell;'; do
            grep -qxF -- "$line" $d || fail "$d lacks: $line"
          done
          ! grep -q '^MimeType=' $d && [[ ! -e $workPkg/share/icons ]] || fail "work handles paseo:// or installs the icons"

          inner=$(grep -- '-paseo-state-inner$' $stateClosure/store-paths)/bin/paseo-state-inner
          h=/home/alice/.local/share/agent-sandbox/paseo/home
          for line in "readonly PASEO_CONFIG=$h/.paseo/config.json" "readonly CLAUDE_JSON=$h/.claude.json" \
            "readonly MCP_SERVERS=$SERVERS"; do
            grep -qxF -- "$line" $inner || fail "$inner lacks: $line"
          done
          ! grep -qi codex $inner || fail "$inner writes something of Codex's"
          jq -e 'keys == ["permissions"]' $SERVERS >/dev/null || fail "the servers: $(<$SERVERS)"

          [[ $(attached /etc/codex/config.toml) == "$codexConfig" ]] || fail "no /etc/codex/config.toml"
          [[ $(attached /etc/opencode/opencode.json) == "$opencodeMain" ]] || fail "no /etc/opencode/opencode.json"
          python3 -c '
          import sys, tomllib
          c = tomllib.load(open(sys.argv[1], "rb"))
          assert set(c) == {"developer_instructions", "mcp_servers"}, c.keys()
          assert set(c["mcp_servers"]) == {"permissions"} and set(c["mcp_servers"]["permissions"]) == {"command", "args"}, c
          d = c["developer_instructions"]
          assert d.startswith("# Your environment\n"), d[:80]
          assert "\n## Mounts\n" in d and "\n## Paseo\n" in d and "\n## PATH\n" in d, "a part missing"
          ' $codexConfig || fail "Codex's config: $(<$codexConfig)"
          python3 -c '
          import sys, tomllib
          c = tomllib.load(open(sys.argv[1], "rb"))
          assert set(c) == {"mcp_servers"}, c.keys()
          ' $codexDocOff || fail "Codex's config with environmentDoc off: $(<$codexDocOff)"
          python3 -c '
          import json, sys
          c = json.load(open(sys.argv[1]))
          assert set(c) == {"mcp", "instructions"}, c.keys()
          s = c["mcp"]["servers"]
          assert set(s) == {"permissions", "plain"}, s
          assert s["plain"] == {"type": "local", "command": ["/srv/bin/plain", "x"], "environment": {"A": "1"}}, s["plain"]
          assert s["permissions"]["type"] == "local" and s["permissions"]["command"][1:] == ["mcp"], s["permissions"]
          [doc, instructions] = [open(f).read() for f in c["instructions"]]
          assert doc.startswith("# Your environment\n") and "\n## PATH\n" in doc, doc[:80]
          assert instructions == "Run memo.\n", instructions
          ' $opencodeConfig || fail "OpenCode's config: $(<$opencodeConfig)"
          python3 -c '
          import sys, tomllib
          [d, both, only] = [tomllib.load(open(f, "rb")).get("developer_instructions") for f in sys.argv[1:]]
          assert both == d + "\nRun memo.\n", both[-200:]
          assert only == "Run memo.\n", only
          ' $codexConfig $codexInstructions $codexInstructionsOnly || fail "Codex's developer_instructions with instructions"
          python3 -c '
          import sys, tomllib
          c = tomllib.load(open(sys.argv[1], "rb"))
          assert set(c) == {"developer_instructions", "mcp_servers", "analytics", "check_for_update_on_startup"}, c.keys()
          assert c["analytics"] == {"enabled": False} and c["check_for_update_on_startup"] is False, c
          assert c["developer_instructions"].startswith("# Your environment\n"), c["developer_instructions"][:80]
          ' $codexSettings || fail "Codex's config with codex.settings: $(<$codexSettings)"

          mkdir -p cwd/proj && cd cwd
          got=$(bash -c "$prelude"'
          printf "%s\n" "$@"' _ proj . /abs paseo://h/s/agent/a --shell file-or-nothing)
          [[ $got == "$PWD/proj"$'\n'"$PWD"$'\n/abs\npaseo://h/s/agent/a\n--shell\nfile-or-nothing' ]] || fail "the prelude gave: $got"
          cd ..

          # config-defaults.json stands in for the defaults Paseo writes to a fresh home. It is compared with the
          # literal that the source hands to PersistedConfigSchema.parse; what Paseo writes is that literal after the
          # schema, which at v0.22.1 leaves it as it is: the transform on daemon only renames allowedHosts, which the
          # literal lacks, and nothing in it has a default. The literal takes its listen address from the constants of
          # daemon-config-layout.ts.
          node -e '
            const fs = require("fs");
            const consts = {};
            for (const [, name, expr] of fs.readFileSync(process.argv[2], "utf8").matchAll(/^export const (\w+) = (.+);$/gm))
              consts[name] = Function(...Object.keys(consts), "return " + expr)(...Object.values(consts));
            const src = fs.readFileSync(process.argv[1], "utf8");
            const m = src.match(/DEFAULT_PERSISTED_CONFIG = PersistedConfigSchema\.parse\((\{[\s\S]*?\n\})\) as PersistedConfig;/);
            if (!m) throw new Error("no DEFAULT_PERSISTED_CONFIG");
            console.log(JSON.stringify(Function(...Object.keys(consts), "return " + m[1])(...Object.values(consts))));
          ' $upstreamConfig $upstreamLayout >upstream.json
          jq -e --slurpfile d $DEFAULTS '. == $d[0]' upstream.json >/dev/null || fail "Paseo's defaults: $(<upstream.json)"

          INNER=$(grep -oP '^readonly COMMAND=\K\S+' $buildState/bin/paseo-state) bash $homeTest

          # The consumer adds the agent CLIs.
          path=$(awk '/^## / { on = $0 == "## PATH"; next } on' $doc)
          grep -qF 'coreutils' <<<"$path" || fail "the doc's PATH section: $path"
          ! grep -qiE 'claude-code|codex' <<<"$path" || fail "PATH holds an agent CLI: $path"
          touch $out
        '';

    scripts = pkgs.runCommand "scripts-check" { nativeBuildInputs = [ pkgs.shellcheck ]; } ''
      shellcheck ${../../scripts}/*.sh ${../home/sandbox}/*.sh ${../home/claude-desktop}/*.sh ${../home/paseo}/*.sh ${./paseo-home.sh}
      touch $out
    '';
  };
}
