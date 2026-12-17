{
  self,
  inputs,
  pkgs,
}:
let
  inherit (pkgs) lib;
  # Both modules and a user alice, who sets claude-desktop to `cfg`
  aliceModule = cfg: {
    imports = [
      inputs.home-manager.nixosModules.home-manager
      self.nixosModules.agent-sandbox
      # Twice, as when another flake's module imports it too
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
          # As nixpkgs' nvidia module links it, which the gpu feature takes into the sandbox's /etc. Not in aliceModule,
          # which the VM test's workstation shares: no launcher there has gpu on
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
    # The default launcher alone; work goes without
    features.gpu.enable = true;
    # /dev/kvm and gpu's /dev/nvidiactl again, each bound once
    permissions.devices = {
      "/dev/nvidiactl" = { };
      "/dev/kvm" = { };
    };
    extraPath = [ "/srv/bin" ];
    permissions.binds = {
      "/srv/project".rw = true;
      "/srv/docs" = { };
      "/srv/hidden".mcp = false;
      # A module default, overridden by its sandbox path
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
    launchers.work.permissions.binds."/srv/work".rw = true;
  };
  system = nixos enabled;
  # A second, minimal app on the sandbox's core, for the checks alone: the stub app (stub-app.nix) in another shape (its
  # program not named as the app, two .desktop files, neither with Actions=), in the core's FHS env through sl's
  # helpers, keeping .stand-in in the home. `over` overrides the descriptor's fields
  standInDescriptor = {
    name = "stand-in";
    appId = "org.example.StandIn";
    displayName = "Stand-in";
    agent = "The stand-in";
    description = "A stand-in app";
    environmentPath = "/etc/stand-in/environment.md";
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
  # alice with Claude Desktop as `enabled` has it and the stand-in app with `over`, each with a launcher work; `cfg` more
  # of alice's Home Manager config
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
  # alice with Claude Desktop as `enabled` has it and Paseo with `cfg`, beside more of alice's Home Manager config,
  # `hmCfg`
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
  # A Paseo plugin of a manifest alone, as plugins.<id> takes it
  paseoPlugin =
    name:
    pkgs.writeTextDir "paseo-plugin.json" (
      builtins.toJSON {
        id = name;
        requirements.paseo = ">=0.8.0";
      }
    );
  # Paseo with a launcher work and the broker on, two plugins on the default launcher (one off when it lands) and one
  # on work, and initial settings on the default launcher: one over a default of Paseo's, a list replacing another, and
  # keys Paseo's defaults lack
  paseoSystem = withPaseo {
    permissions.broker.enable = true;
    plugins.greet = paseoPlugin "greet";
    plugins.quiet = {
      source = paseoPlugin "quiet";
      enabled = false;
    };
    launchers.work.plugins.greet = "${paseoPlugin "work-greet"}";
    initialSettings = {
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
  # The cap on a sandbox's name, <app>[-<launcher>], as the broker's sockets set it, and so on a launcher name of
  # Claude Desktop's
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
  # alice's programs.mcp set to `mcp`, and claude-desktop to `cfg` more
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
  # alice in a group of her own, not in users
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
  # patch-asar.sh on stub asars: the tray icon picker with and without its GNOME case, the app's notification backend
  # choice as 4.x has it (the app the checks build predates it) made false, and the way to the session manager as
  # 4.23118 and 5.1231 have it, with notify.js next to its chunk and required from main, then run
  # (claude-desktop-notify.js); the build refusing an app with two places picking the backend or two ways to the manager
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
        # The tray icon picker before 5.1231, with its GNOME case, and from 5.1231, without
        gnome='e||rk()==="gnome"||a.nativeTheme.shouldUseDarkColors?'
        dark='e||a.nativeTheme.shouldUseDarkColors?'
        manager='let{claudeCodeSessionManager:s}=await Promise.resolve().then((()=>require("./index.chunk-m.js"))).then((e=>e.t))'
        # From 5.1231 the chunk exports the manager itself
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
  # alice with the permissions broker, given to the work launcher
  aliceWork =
    (system.extendModules {
      modules = [
        {
          home-manager.users.alice = {
            agent-sandbox.claude-desktop.launchers.work = {
              permissions = {
                broker.enable = true;
                folders."/srv/notes" = { };
                # Off: not in the broker's config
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
                # By name, the capability unless it says another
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
  # Another environmentFile, the rest as in enabled
  customDoc = sandboxedOf (
    nixos (enabled // { environmentFile = pkgs.writeText "custom-environment.md" "custom"; })
  );

  # Run by nix-unit through the flake's tests output, see claude-desktop-eval
  evalTests = {
    testAssertionsHold = {
      expr = failedAssertions system;
      expected = [ ];
    };
    testWorkAssertionsHold = {
      expr = lib.filter (a: !a.assertion) aliceWork.assertions;
      expected = [ ];
    };
    # memo.enable is gone, with a notice of what replaces it
    testMemoRemoved = {
      expr = map (a: a.message) (failedAssertions (nixos (enabled // { memo.enable = true; })));
      expected = [
        "agent-sandbox.claude-desktop: memo.enable is removed: every sandbox has its memo stores in /etc/agent-sandbox. List /etc/agent-sandbox/*.memo in memo's config, and give the launcher memo's package in path and memo's config in files"
      ];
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
    # The host side of the sandbox network comes with the sandbox, and only then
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
    # Named uplinks reach both units and the udev rule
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
    # agent-sandbox.hooks: their config and the wrapper with the union of their capabilities, setgid sandbox-hooks, only
    # with hooks and a sandbox user, the group with a sandbox user alone; store paths and capabilities that exist alone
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
          # The group with the sandbox, hooks or not, for files a hook reads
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
    # The launchers get --hooks only with start hooks, and run the stop hooks when any hooks are there; a launcher's
    # permissions.network.hooks reach its helper's --net, of that launcher alone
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
              # The hooks get the sandbox's name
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
    # permissions.network.hooks reach the helper in the order of their names, whatever order they were written in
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
    # systemd-networkd leaves the netkit primaries alone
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
    # hardware.graphics only while a launcher has the gpu feature on, the default one or another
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
    # cuda only beside gpu, on the default launcher and on another; off, it needs nothing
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
    # The module mkForces them, so only a higher priority gets past it
    testNetnsAssertionNetwork = {
      expr = lib.length (
        failedAssertions (nixos (enabled // { sandbox.bubblewrap.network = lib.mkOverride 10 false; }))
      );
      expected = 1;
    };
    testNetnsAssertionPasta = {
      expr = lib.length (
        failedAssertions (nixos (enabled // { sandbox.pasta.package = lib.mkOverride 10 pkgs.passt; }))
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
    # A launcher with permissions.network.enable off: its netns without a netkit pair (no --net for the bwrap of nixpak) and no DNS
    # followed (the launcher config), the default launcher with both, the assertions holding
    testNetworkOff =
      let
        sys = nixos (lib.recursiveUpdate enabled { launchers.work.permissions.network.enable = false; });
        c = sys.config.home-manager.users.alice.agent-sandbox.claude-desktop;
        of = l: {
          net = lib.any (r: lib.hasInfix "'--net=" (r.text or "")) l.build.storeRoots;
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
            network = true;
          };
          work = {
            net = false;
            network = false;
          };
          failed = [ ];
        };
      };
    # No standing port grant without a network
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
    # S14: no bind reaches a launcher's state or the runtime dir
    # A directory an app keeps in the home, bound read-only from the host: the host's alone, so not among the
    # directories the state script works in (and binds read-write, confine.sh); read-write it is
    testReadOnlyHomeBind = {
      expr =
        map
          (
            rw:
            (nixos (enabled // { permissions.binds."/home/alice/.config/Claude".rw = lib.mkForce rw; }))
            .config.home-manager.users.alice.agent-sandbox.claude-desktop.build.launcherConfig.homeDirs
          )
          [
            false
            true
          ];
      expected = [
        [
          "/home/alice/.local/share/claude-desktop/home"
          "/home/alice/.claude"
        ]
        [
          "/home/alice/.local/share/claude-desktop/home"
          "/home/alice/.claude"
          "/home/alice/.config/Claude"
        ]
      ];
    };
    testStateBinds = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              permissions.binds."/srv/local".src = "/home/alice/.local/";
              permissions.binds."/srv/run".src = "/run/user/1000";
              permissions.binds."/srv/sock".src = "/run/user/1000/agent-sandbox/claude-desktop-permissions-control.sock";
              # Another socket there is the user's call
              permissions.binds."/srv/agent".src = "/run/user/1000/ssh-agent.sock";
              launchers.work.permissions.binds."/srv/other".src = "/home/alice/.local/share/claude-desktop/home";
              launchers.work.permissions.binds."/srv/store".src =
                "/home/alice/.local/share/claude-desktop-work/nix-store.id";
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
            ''permissions.binds."/srv/local" binds /home/alice/.local/''
            ''permissions.binds."/srv/run" binds /run/user/1000''
            ''permissions.binds."/srv/sock" binds /run/user/1000/agent-sandbox/claude-desktop-permissions-control.sock''
            ''launchers.work.permissions.binds."/srv/other" binds /home/alice/.local/share/claude-desktop/home''
            ''launchers.work.permissions.binds."/srv/store" binds /home/alice/.local/share/claude-desktop-work/nix-store.id''
          ];
    };
    # L10: no bind's source lies where the sandbox can put a link, which bwrap would follow at the next launch
    testNestedBinds = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              # Beneath a read-write bind, under its own path and under another, read-only or not
              permissions.binds."/srv/project/vendor" = { };
              permissions.binds."/srv/elsewhere" = {
                src = "/srv/project/secrets/";
                rw = true;
              };
              # Beneath the sandbox's home and its scratchpad, which it writes as well
              permissions.binds."/srv/own".src = "/home/alice/.local/share/claude-desktop/home/notes";
              permissions.binds."/srv/scratch".src = "/home/alice/.local/share/claude-desktop/tmp-scratchpad/x";
              # A device beneath a read-write bind, and one that isn't
              permissions.devices = {
                "/srv/project/dev/node" = { };
                "/dev/fuse" = { };
                # Not bound
                "/srv/project/dev/off".enable = false;
              };
              # Fine: beneath a read-only bind, the same source as a read-write one, one that merely starts like it,
              # beneath one that is off, and beneath another launcher's read-write bind
              permissions.binds."/srv/docs/api" = { };
              permissions.binds."/srv/again".src = "/srv/project";
              permissions.binds."/srv/project-old" = { };
              permissions.binds."/srv/off" = {
                enable = false;
                rw = true;
              };
              permissions.binds."/srv/off/inner" = { };
              permissions.binds."/srv/work/inner" = { };
              launchers.work.permissions.binds."/srv/project/inner" = { };
            }
          )
        )
      );
      expected = map (
        b:
        "agent-sandbox.claude-desktop: ${b}, a directory the sandbox writes: it can put a link in its place, which the next launch would follow to anything you reach. Bind it from somewhere the sandbox can't write, or leave it to the bind that holds it"
      ) [
        ''permissions.binds."/srv/elsewhere" binds /srv/project/secrets/, which lies beneath /srv/project''
        ''permissions.binds."/srv/own" binds /home/alice/.local/share/claude-desktop/home/notes, which lies beneath /home/alice/.local/share/claude-desktop/home''
        ''permissions.binds."/srv/project/vendor" binds /srv/project/vendor, which lies beneath /srv/project''
        ''permissions.binds."/srv/scratch" binds /home/alice/.local/share/claude-desktop/tmp-scratchpad/x, which lies beneath /home/alice/.local/share/claude-desktop/tmp-scratchpad''
        ''permissions.devices."/srv/project/dev/node", which lies beneath /srv/project''
      ];
    };
    testUnitsOwnNames = {
      expr = map (a: a.message) (
        failedAssertions (nixos (enabled // { units."claude-desktop-store-gc.timer" = "[Timer]"; }))
      );
      expected = [
        "agent-sandbox.claude-desktop: units starting with claude-desktop- are the module's own: claude-desktop-store-gc.timer"
      ];
    };
    # The timers' frequencies: the defaults on the default launcher, on work a calendar spec of its own and the prune's
    # timer left out (the GC's path unit and both services stay), a value of two lines refused
    testTimerFrequencies =
      let
        c =
          (nixos (
            lib.recursiveUpdate enabled {
              launchers.work = {
                storeGc.frequency = "Mon *-*-* 04:00";
                scratchpadPrune.frequency = null;
              };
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
            "claude-desktop-store-gc.timer" = timer "weekly";
            "claude-desktop-scratchpad-prune.service" = true;
            "claude-desktop-scratchpad-prune.timer" = timer "daily";
          };
          work = {
            "claude-desktop-store-gc.service" = true;
            "claude-desktop-store-gc.path" = true;
            "claude-desktop-store-gc.timer" = timer "Mon *-*-* 04:00";
            "claude-desktop-scratchpad-prune.service" = true;
          };
          twoLines = false;
        };
      };
    testLauncherName = {
      expr = map (a: a.message) (failedAssertions (nixos (enabled // { launchers.Work = { }; })));
      expected = [ "agent-sandbox.claude-desktop: launcher name Work must match [a-z][a-z0-9-]*" ];
    };
    # At the cap on a launcher name's length, and past it. The cap is the Go tests' on the sandbox's name, which bind
    # the sockets at it, less the app's name and its -, so the module's has to agree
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
    # The sockets bound by a path the sandbox's name is in, for a launcher name at the cap and the longest runtime dir
    # (/run/user/4294967294): the broker's two, the launcher's warning socket, and the varlink socket of the sandbox's
    # journald namespaces, which the NixOS module starts. None past a socket path's 107 bytes, the longest at them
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
                # The app's unit, as the module names it (appUnit in its lib.nix)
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
    # The cap as the Go side has it: the module's (lib.nix), the tests that bind the warning socket and the broker's at
    # it, and the helpers' check of a sandbox name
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
    # A second app next to Claude Desktop: no assertion fails, and each of the four sandboxes (two apps, each with its
    # default launcher and a launcher work) has a state dir, units, a slice, journal namespaces, an app ID, an app pid
    # and a name for the helpers of its own. The NixOS module runs every sandbox's journal namespaces, and netns-netkit's
    # primaries, which it names by a hash of the sandbox's name (cmd/netns-netkit/addr.go, primaryName), differ: the two
    # default launchers no longer both give the helpers an empty name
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
          "scratchpad"
          "unit"
          "slice"
          "journal"
          "sandboxJournal"
          "appId"
          "appPid"
          "storeRootsLink"
        ];
        # As primaryName has it for alice's uid, 1000: rs in base 36
        primary = name: "sbx-rs-${builtins.substring 0 8 (builtins.hashString "sha256" name)}";
        # The --net of nixpak's bwrap, which gives netns-netkit the name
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
    # Paseo next to Claude Desktop, each with a launcher work: no assertion fails, the four sandboxes' names and ids
    # differ, Paseo's launchers have their app IDs, its own words and no app arguments (the argv trap), and its broker
    # calls the agent Paseo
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
            stateDir = "/home/alice/.local/share/paseo";
            homeDirs = [ "/home/alice/.local/share/paseo/home" ];
          };
          work = {
            sandbox = "paseo-work";
            appId = "sh.paseo.Paseo.work";
            app = "Paseo";
            appArgs = [ ];
            unit = "paseo-work-app.service";
            stateDir = "/home/alice/.local/share/paseo-work";
            homeDirs = [ "/home/alice/.local/share/paseo-work/home" ];
          };
          agent = "Paseo";
        };
      };
    # The state step's paths: in the sandbox's home by default, with no host bind for any of it (the default launcher
    # too, unlike Claude Desktop's), and a bound source where the consumer binds ~/.paseo or ~/.codex, which the step
    # then works in; ~/.claude.json bound as a file is left alone
    testPaseoState =
      let
        vars = l: {
          inherit (l.build.stateVars)
            PASEO_CONFIG
            CLAUDE_JSON
            MCP_RECORD
            ;
          inherit (l.build.launcherConfig) homeDirs;
          binds = lib.filter (lib.hasPrefix "/home/alice/") (lib.attrNames l.permissions.binds);
        };
        boundWith =
          rw:
          (withPaseo {
            permissions.binds = {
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
        h = "/home/alice/.local/share/paseo/home";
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
            binds = [ ];
          };
          # A read-write ~/.paseo is Paseo's own home on both sides: its config.json still gets the dictation default
          bound = {
            PASEO_CONFIG = "/srv/paseo/config.json";
            CLAUDE_JSON = "";
            MCP_RECORD = "${h}/.local/state/agent-sandbox/mcp-servers.json";
            homeDirs = [
              h
              "/srv/paseo"
            ];
            binds = [
              "/home/alice/.claude.json"
              "/home/alice/.paseo"
            ];
          };
          # A read-only one is the host's: never among the directories the step writes
          readOnly = {
            PASEO_CONFIG = "${h}/.paseo/config.json";
            CLAUDE_JSON = "";
            MCP_RECORD = "${h}/.local/state/agent-sandbox/mcp-servers.json";
            homeDirs = [ h ];
            binds = [
              "/home/alice/.claude.json"
              "/home/alice/.paseo"
            ];
          };
        };
      };
    # The agents' MCP servers: the broker's and programs.mcp.servers; the doc bound for Claude Code's managed memory and
    # Codex's system config in the files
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
          claudeMd = "@/etc/claude/environment.md\n";
          codex = true;
        };
      };
    # With claudeCode.environmentImport off, the managed memory isn't mounted
    testPaseoEnvironmentImportOff = {
      expr =
        (withPaseoCfg { claudeCode.environmentImport = false; } { })
        .config.home-manager.users.alice.agent-sandbox.paseo.files."/etc/claude-code/CLAUDE.md".enable;
      expected = false;
    };
    # What Paseo refuses: a remote MCP server or one named paseo, the server Paseo gives every agent, on each launcher;
    # app arguments, which make Paseo run as its CLI; APPIMAGE and PASEO_DESKTOP_WINDOW_CONTROLS
    testPaseoAssertions = {
      expr = map (a: a.message) (
        failedAssertions (
          withPaseoCfg
            {
              build.appArgs = [ "--ozone-platform=wayland" ];
              env.APPIMAGE = "/x";
              launchers.work.env.PASEO_DESKTOP_WINDOW_CONTROLS = "1";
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
        "agent-sandbox.paseo: env must not set PASEO_DESKTOP_WINDOW_CONTROLS (Paseo throws at startup when packaged) or APPIMAGE (electron-updater would update the app)"
        "agent-sandbox.paseo: Paseo takes no arguments but an absolute directory and a paseo://h/<server>/agent/<agent> link, and runs as its CLI on any other; pass Chromium's switches in env.PASEO_ELECTRON_FLAGS"
        "agent-sandbox.paseo: mcpServers.remote is a remote server (url), and the app starts local ones alone, from their command; switch it off with mcpServers.remote.enabled = false"
        "agent-sandbox.paseo: launchers.work.mcpServers.paseo has the name of the server Paseo gives its agents itself; rename the server"
        "agent-sandbox.paseo: launchers.work.env must not set PASEO_DESKTOP_WINDOW_CONTROLS (Paseo throws at startup when packaged) or APPIMAGE (electron-updater would update the app)"
        "agent-sandbox.paseo: launchers.work.mcpServers.remote is a remote server (url), and the app starts local ones alone, from their command; switch it off with mcpServers.remote.enabled = false"
        # Claude Desktop's, on the same servers
        "agent-sandbox.claude-desktop: mcpServers.remote is a remote server (url), and the app starts local ones alone, from their command; switch it off with mcpServers.remote.enabled = false"
        "agent-sandbox.claude-desktop: launchers.work.mcpServers.remote is a remote server (url), and the app starts local ones alone, from their command; switch it off with mcpServers.remote.enabled = false"
      ];
    };
    # The plugins each launcher gets: at their store paths, a package or a path in the store alike, the switch as it
    # lands, the file of them in the sandbox's closure, the record in the home; none without plugins
    testPaseoPlugins =
      let
        # What plugins.nix writes as JSON, as the file can't be read at evaluation; paseo-home.sh reads the file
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
          record = "/home/alice/.local/share/paseo-work/home/.local/state/agent-sandbox/paseo-plugins.json";
        };
      };
    # The initial settings each launcher gets: the file of them in the sandbox's closure and the state script's
    # variables; work, which sets none, an empty object
    testPaseoInitialSettings =
      let
        initial = l: l.build.stateVars.PASEO_INITIAL;
        roots = l: map toString l.build.storeRoots;
      in
      {
        expr = {
          default = builtins.fromJSON (builtins.readFile (initial paseo));
          work = builtins.fromJSON (builtins.readFile (initial paseo.launchers.work));
          inClosure = lib.elem (initial paseo) (roots paseo);
          workInClosure = lib.elem (initial paseo.launchers.work) (roots paseo.launchers.work);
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
    # Initial settings that would put the daemon's password in the store, or plugins past their option, on the default
    # launcher and another
    testPaseoInitialSettingsAssertions = {
      expr = map (a: a.message) (
        failedAssertions (withPaseo {
          initialSettings.daemon.auth.password = "$2b$10$hash";
          initialSettings.daemon.listen = "127.0.0.1:6767";
          launchers.work.initialSettings.plugins.review = {
            source = "directory";
            path = "/srv/review";
          };
        })
      );
      expected = [
        "agent-sandbox.paseo: initialSettings must not set daemon.auth: it would put the daemon's password in the Nix store. Set it with `paseo daemon set-password`"
        "agent-sandbox.paseo: launchers.work.initialSettings must not set plugins, which the option plugins sets"
      ];
    };
    # A plugin ID Paseo's config refuses, on the default launcher and another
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
    # A launcher whose sandbox name another app's default launcher has: refused, as their units, state dirs and the
    # helpers' names would be one
    testSandboxNameCollision = {
      expr = map (a: a.message) (failedAssertions (withStandIn "claude-desktop-work"));
      expected = [
        "agent-sandbox: two sandboxes share a name, which their units, state dirs and the helpers' names would share too: claude-desktop-work. A launcher's name joins its app's with a -, so rename the launcher"
      ];
    };
    # An app ID one sandbox of another app has, here the stand-in's as Claude Desktop's launcher work's: refused, as
    # the launcher's re-entry and the broker find a sandbox by it
    testAppIdCollision = {
      expr = map (a: a.message) (failedAssertions (withStandInCfg { appId = "com.anthropic.Claude.work"; } { }));
      expected = [
        "agent-sandbox: two sandboxes share an app ID, by which the launcher and the permissions broker find a running sandbox: com.anthropic.Claude.work. A named launcher's is its app's with .<name>"
      ];
    };
    # An app's name that no sandbox name may start with
    testAppName = {
      expr = map (a: a.message) (failedAssertions (withStandInCfg { name = "Stand-in"; } { }));
      expected = [
        "agent-sandbox: the app's name Stand-in must match [a-z][a-z0-9-]* and be at most ${toString sandboxNameMax} characters, as the names of its sandboxes start with it"
      ];
    };
    # What the split rests on: no app's sandbox binds another app's state, either way, and the broker of each denies
    # every app's state dirs
    testCrossAppState =
      let
        sys = withStandInCfg { } {
          agent-sandbox.claude-desktop.permissions.binds."/srv/si".src = "/home/alice/.local/share/stand-in/home/x";
          agent-sandbox.stand-in.launchers.work.permissions.binds."/srv/cd".src =
            "/home/alice/.local/share/claude-desktop-work";
          agent-sandbox.claude-desktop.launchers.work.permissions.broker.enable = true;
          agent-sandbox.stand-in.permissions.broker.enable = true;
        };
        hm = sys.config.home-manager.users.alice.agent-sandbox;
      in
      {
        expr = {
          failed = map (a: a.message) (failedAssertions sys);
          denied = map (c: c.denied) [
            hm.claude-desktop.launchers.work.build.permissionsConfig
            hm.stand-in.build.permissionsConfig
          ];
        };
        expected = {
          failed = [
            "agent-sandbox.claude-desktop: permissions.binds.\"/srv/si\" binds /home/alice/.local/share/stand-in/home/x, which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or agent-sandbox dir; no sandbox may reach those"
            "agent-sandbox.stand-in: launchers.work.permissions.binds.\"/srv/cd\" binds /home/alice/.local/share/claude-desktop-work, which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or agent-sandbox dir; no sandbox may reach those"
          ];
          denied =
            let
              all = [
                "/home/alice/.local/share/claude-desktop"
                "/home/alice/.local/share/claude-desktop-work"
                "/home/alice/.local/share/stand-in"
                "/home/alice/.local/share/stand-in-work"
                "\${XDG_RUNTIME_DIR}"
              ];
            in
            [
              all
              all
            ];
        };
      };
    # The broker's exclusive locks lie in the runtime dir every launcher shares, so a bind of them is refused with it
    testLockDirBind = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (enabled // { permissions.binds."/srv/locks".src = "/run/user/1000/agent-sandbox/locks"; })
        )
      );
      expected = [
        "agent-sandbox.claude-desktop: permissions.binds.\"/srv/locks\" binds /run/user/1000/agent-sandbox/locks, which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or agent-sandbox dir; no sandbox may reach those"
      ];
    };
    testLauncherNetnsAssertion = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (enabled // { launchers.work.sandbox.pasta.package = lib.mkOverride 10 pkgs.passt; })
        )
      );
      expected = [
        "agent-sandbox.claude-desktop: the sandbox always gets its own netns with a netkit pair; launchers.work.sandbox must not change bubblewrap.network or pasta"
      ];
    };
    # The proxy's rules: the portal's, and with the tray feature its item's name and the watcher's; a launcher's own
    # pid, and the user's merged in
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
        };
      expected = {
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
    # nixpak's own D-Bus rules would be argv the proxy refuses, and a name the proxy refuses fails at launch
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
    # The proxy's rule syntax and caps, at eval: a rule it refuses or a config past its caps fails here, not at launch.
    # 64 rules a list and 64 names may be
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
                # Over 64 KiB in one rule
                "org.test.Big".call = [ "@/${lib.strings.replicate (64 * 1024) "a"}" ];
              };
              # With the portal's, 65 names; the default launcher's 64 above and its own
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
    # Each app gets a pid of its own, so their tray items don't clash on the session bus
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
    # Its own binds only: ~/.claude lives in its home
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
    # The sandbox's own, then programs.mcp.servers, in every launcher. Disabled ones left out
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
    # Only a launcher with the broker gets its MCP server, given the host commands' declarations (checked in the
    # closure: without run)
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
    # Standing grants only with the broker, of a host command or host socket it has or a port, never of folders; a port's
    # params as the broker takes them, and no host socket or command named after the port capability. Each names its
    # entry; one that is off is left alone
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
                  # Not given: nothing of it is checked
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
        "agent-sandbox.claude-desktop: launchers.work.permissions.grants.folder: folders get no standing grants, a folder that should always be there is a bind (permissions.binds)"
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
    # What the broker's config gets of the attrsets: the folders by path and the standing grants by name, in that order
    # and without the ones that are off, a grant's capability its name unless it says another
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
    # Host sockets the broker would refuse, caught at eval: a bad name or one host commands have, neither or both of a
    # path and an instances glob, a D-Bus bus, $XDG_RUNTIME_DIR as a whole and the launchers' own sockets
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
    # Host commands the broker would refuse, caught at eval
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
                # Without the user's words: no title, a command without its phrase, one on two lines, one too long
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
                  # Characters, not bytes, as the broker counts: Danish of 46 (49 bytes) and 80 (87 bytes), CJK of 80
                  # (240 bytes), all fine; CJK of 81 and Danish of 81 too long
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
    # S14 by every spelling: a bind's source is read as written, so it has to be the one spelling of its path, and
    # /proc and /var/run name every path of the host again. One trailing slash aside
    testBindSpellings = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              permissions.binds."/srv/a".src = "/run/user//";
              permissions.binds."/srv/b".src = "/run/./user/1000";
              permissions.binds."/srv/c".src = "//run/user/1000";
              permissions.binds."/srv/d".src = "/home/alice/.local/share/claude-desktop/home/..";
              permissions.binds."/srv/e".src = "/home/alice/.local//share/claude-desktop-work";
              permissions.binds."/srv/f".src = ".local/share/claude-desktop-work";
              permissions.binds."/srv/g".src = "/var/run/user/1000";
              permissions.binds."/srv/h".src = "/proc/self/root/run/user/1000";
              permissions.binds."/srv/i".src = "/proc";
              # Clean but for its slash, and nothing no sandbox may reach
              permissions.binds."/srv/ok".src = "/srv/ok/";
              # Not bound
              permissions.binds."/srv/off" = {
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
            "agent-sandbox.claude-desktop: permissions.binds.${b}, which isn't an absolute path in its clean form (no ., .. or empty segments); the checks on what no sandbox may reach read it as written"
          )
          [
            ''"/srv/a" binds /run/user//''
            ''"/srv/b" binds /run/./user/1000''
            ''"/srv/c" binds //run/user/1000''
            ''"/srv/d" binds /home/alice/.local/share/claude-desktop/home/..''
            ''"/srv/e" binds /home/alice/.local//share/claude-desktop-work''
            ''"/srv/f" binds .local/share/claude-desktop-work''
          ]
        ++
          map
            (
              b:
              "agent-sandbox.claude-desktop: permissions.binds.${b}, which is /proc or /var/run or lies in one, where every path of the host has another name; no sandbox may reach those"
            )
            [
              ''"/srv/g" binds /var/run/user/1000''
              ''"/srv/h" binds /proc/self/root/run/user/1000''
              ''"/srv/i" binds /proc''
            ];
    };
    # S14 for devices, bound read-write from their own path: none that a bind's source may not be
    testStateDevices = {
      expr = map (a: a.message) (
        failedAssertions (
          nixos (
            lib.recursiveUpdate enabled {
              permissions.devices = {
                "/dev/nvidiactl" = { };
                "/run/user/1000" = { };
                "/home/alice/.local/share/claude-desktop-work" = { };
                "/dev/../run/user/1000" = { };
                "/proc/1/root" = { };
                # Not bound
                "/run/user/1001".enable = false;
              };
            }
          )
        )
      );
      expected = [
        ''agent-sandbox.claude-desktop: permissions.devices."/dev/../run/user/1000", which isn't an absolute path in its clean form (no ., .. or empty segments); the checks on what no sandbox may reach read it as written''
        ''agent-sandbox.claude-desktop: permissions.devices."/home/alice/.local/share/claude-desktop-work", which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or agent-sandbox dir; no sandbox may reach those''
        ''agent-sandbox.claude-desktop: permissions.devices."/proc/1/root", which is /proc or /var/run or lies in one, where every path of the host has another name; no sandbox may reach those''
        ''agent-sandbox.claude-desktop: permissions.devices."/run/user/1000", which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or agent-sandbox dir; no sandbox may reach those''
      ];
    };
    # A schema keyword the broker doesn't read (its schema package decodes leniently) would load and restrict nothing:
    # refused wherever a schema goes, as is a schema without a type of the broker's. Every keyword it has passes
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
                  # No type: the broker refuses the schema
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
    # Host sockets the eval check took and the daemon refuses at its start, or reads as another path: ~ alone, a
    # variable past the leading one (the daemon expands any its environment has), no description, and an instances
    # glob that isn't one * without ? or [
    # A host socket opened by a host command capability's grants: in the broker's config, and the assertions on it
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
    # Host commands the daemon refuses at its start (checkBounding, hostcmd's Check), caught at eval: instances on two
    # bounding arguments, on one that isn't a string, as a glob it doesn't take or on a free argument, no description,
    # nothing to run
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
    # Standing grants the daemon refuses at its start (checkStanding), caught at eval: a parameter the capability
    # doesn't take, a value its bounding argument doesn't (type, enum, bounds, length; a pattern is the daemon's to
    # match), params that are no object, and one given twice, under two names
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
                  # A bounding argument left out is a value of its own
                  vm = { };
                  agent = { };
                  vm-host = {
                    capability = "vm";
                    params.host = "desktop";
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
                  # The same grant under another name, twice over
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
                  # Off: the same grant once more, and not counted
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
    # The module's features: all off unless turned on, except notifications and open-uri, which follow
    # permissions.network.enable unless set. What each adds while it is on: notifications the portal's Notification and
    # open-uri its OpenURI, each the only rule in the proxy config that names its interface; kvm its device, audio the
    # two sockets and /etc/alsa, gpu nixpak's gpu, the drivers among the store roots, NVIDIA's nodes and /etc/egl, cuda
    # /dev/nvidia-uvm, the tray its bus entries (without a network too), keep-awake its two calls. Also what the
    # Permissions window and environment.md list of them. An entry a feature adds is turned off like any other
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
        # No feature on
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
    # A feature of the consumer's: its body is definitions of the launcher's permissions options, merged in while it
    # is on (a mkForce inside it kept, an entry of every kind), and nothing of it while it is off; the launcher it is
    # on alone. The broker's overview lists the ones that are on, by name, with description and note
    testOwnFeatures =
      let
        notes = on: {
          enable = on;
          description = "The notes folder";
          note = "Read-only.";
          permissions = {
            binds."/srv/notes" = { };
            # Over the launcher's own read-write bind of it
            binds."/srv/project".rw = lib.mkForce false;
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
              notes = l.permissions.binds ? "/srv/notes";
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
              projectRw = c.permissions.binds."/srv/project".rw;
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
    # A feature that is on needs a name the window and environment.md can show, a description, and both on one line;
    # one that is off needs none. What a feature adds is checked as what the launcher sets itself: here a bind of
    # the runtime dir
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
                  permissions.binds."/srv/run".src = "/run/user/1000";
                };
                # Off: nothing of it is checked or added
                off = {
                  description = "";
                  permissions.binds."/srv/off-run".src = "/run/user/1000";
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
          ''agent-sandbox.claude-desktop: permissions.binds."/srv/run" binds /run/user/1000, which holds or lies in a launcher's state dir, or holds $XDG_RUNTIME_DIR or lies in its .flatpak or agent-sandbox dir; no sandbox may reach those''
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
    # A launcher's own definitions over the filled ones, field by field: a server of programs.mcp.servers and one of the
    # sandbox's switched off on work, a field of each changed, the rest as filled; the default launcher left alone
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
          # The wrapper for its env file, with the launcher's args in it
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
    # What the app can't start: a remote server, unless switched off, and an entry without a command, such as a
    # misspelled name; one of programs.mcp.servers named as one of the sandbox's own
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
  # The VM test's parts as vm-<part>, and vm, which builds them all
  vmParts = import ./vm {
    inherit pkgs aliceModule dbusProxy;
    paseoModule = self.homeModules.paseo;
    broker = self.packages.${pkgs.stdenv.hostPlatform.system}.permissions-broker;
  };
  # The host side of the sandbox network, on machines of its own
  vmAll = vmParts // {
    uplink = import ./uplink.nix {
      inherit pkgs;
      module = self.nixosModules.agent-sandbox;
    };
  };
  vmChecks = lib.mapAttrs' (part: lib.nameValuePair "vm-${part}") vmAll // {
    vm = pkgs.linkFarm "vm-tests" vmAll;
  };
  # vm-loop at 100 launches, for CI: the flake check's 20 keep a local run short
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

    # S12 over the Go sources of every binary (nix/checks/execsites), which no package's own build holds together: no
    # exec with capabilities in a sandbox namespace resolves where the sandbox swaps directories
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
          # The standard library alone: no module to fetch
          go test ./nix/checks/execsites/
          touch $out
        '';

    # The state script's home step, unconfined, for alice with her home in the build's own directory: an app's config
    # it can't merge (truncated) left as it was with a warning, the step going on; Claude Desktop's merged otherwise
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

    # The user units' build taking a calendar spec of the user's and refusing one systemd can't parse, by the timer and
    # the spec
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

    # nix-unit evaluates this flake again inside the build, which can't fetch, so every input (theirs too) comes from
    # the store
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
        # The stack nix gives its evaluator and nix-unit doesn't; 8 MiB overflows
        ulimit -s 61440
        nix-unit --extra-experimental-features flakes ${
          lib.escapeShellArgs (overrides "" (removeAttrs inputs [ "self" ]))
        } --flake ${self}#tests.${pkgs.stdenv.hostPlatform.system}
        touch $out
      '';

    # Builds the sandboxed app (the patched asar and the scripts check themselves while building)
    # and checks what the sandbox gets from the config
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
          inherit asarPatch;
          prelude = system.config.home-manager.users.alice.agent-sandbox.claude-desktop.build.wrapperPrelude;
        }
        ''
          paths=$closure/store-paths
          doc=$(grep -- '-sandbox-environment\.md$' "$paths")
          # The static part is linked, so the sandbox needs it in its store. All of it, markers dropped
          import=$(grep -oxP '@\K/nix/store/[^/]+-claude-desktop-environment/environment\.md' "$doc") || { echo "environment.md lacks the import" >&2; exit 1; }
          grep -qxF -- "''${import%/*}" "$paths" || { echo "$import is not in the closure" >&2; exit 1; }
          grep -qxF '# Your environment' "$import" && grep -qxF '## The Claude Desktop sandbox' "$import" || { echo "$import is not the module's environment.md" >&2; exit 1; }
          grep -qxF '## Nix' "$import" || { echo "$import lacks the sections memo would load" >&2; exit 1; }
          ! grep -qF '<!-- memo' "$import" || { echo "$import keeps the memo markers" >&2; exit 1; }
          custom=$(grep -- '-sandbox-environment\.md$' "$customClosure/store-paths")
          grep -qxP '@/nix/store/[^/]+-custom-environment\.md' "$custom" || { echo "environmentFile is not imported" >&2; exit 1; }
          for line in \
            '- `/srv/project` (rw, MCP)' \
            '- `/srv/docs` (ro, MCP)' \
            '- `/home/alice/.claude` (rw, MCP, from `/srv/claude`)' \
            '- `/nix` (rw, from `/home/alice/.local/share/claude-desktop/nix`)' \
            '- `/nix/store` (rw, from `/home/alice/.local/share/claude-desktop/nix/store`)' \
            '- `/tmp/claude-<uid>` (rw, from `/home/alice/.local/share/claude-desktop/tmp-scratchpad`): Claude Code'"'"'s temp dir with the session scratchpads' \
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

          # nixpak's launcher starts our D-Bus proxy: the dbusProxy wrapper in its config runs the module's dbus-proxy,
          # and xdg-dbus-proxy isn't in the closure
          configs=$(grep -E -- '-nixpak-config\.json$' "$paths") || { echo "no nixpak launcher config" >&2; exit 1; }
          for c in $configs; do
            exe=$(jq -er '.dbusProxy.exe' "$c") || { echo "$c starts no D-Bus proxy" >&2; exit 1; }
            # In nixpak's bwrap, our wrapper, which logs the proxy into the host side's journal namespace
            inner=$(grep -oE '/nix/store/[^ ]+-xdg-dbus-proxy/bin/xdg-dbus-proxy' "$exe") || { echo "$exe runs no proxy wrapper" >&2; exit 1; }
            grep -qF -- '--identifier=dbus-proxy -- ${dbusProxy}/bin/dbus-proxy "$@"' "$inner" ||
              { echo "$inner doesn't run ${dbusProxy} through systemd-cat" >&2; exit 1; }
          done
          ! grep -qxF -- "${pkgs.xdg-dbus-proxy}" "$paths" || { echo "xdg-dbus-proxy is in the closure" >&2; exit 1; }
          # nixpak's launcher is the one nixpak-launcher-reaper.patch made: its reaper has Start (a Go binary keeps its
          # functions' names, stripped too), and no other launcher is in either closure
          for c in "$paths" "$workClosure/store-paths"; do
            nl=$(grep -E -- '-nixpak-launcher-[^/]*$' "$c")
            [[ $(wc -l <<<"$nl") == 1 ]] || { echo "nixpak launchers in the closure: $nl" >&2; exit 1; }
            grep -qaF 'main.(*ChildReaper).Start' "$nl/bin/launcher" || { echo "$nl is nixpak's launcher without the reaper patch" >&2; exit 1; }
          done

          # The tray icon by the colour scheme, also on GNOME (an asar stores its files as they are)
          asar=$(grep -- '-claude-desktop-app\.asar$' "$paths")
          ! grep -qaE '\(\)==="gnome"\|\|[A-Za-z0-9_$.]+\.shouldUseDarkColors\?"TrayIconLinux-Dark\.png"' "$asar" ||
            { echo "the asar picks the white tray icon on GNOME" >&2; exit 1; }
          grep -qaE '[A-Za-z0-9_$]\.shouldUseDarkColors\?"TrayIconLinux-Dark\.png":"TrayIconLinux\.png"' "$asar" ||
            { echo "the asar lost the tray icon's colour scheme check" >&2; exit 1; }

          # app-pid.sh drops the FHS env's ambient capabilities on the way to the app, also when it can't set the pid:
          # here, in a user namespace of its own with every capability ambient, but none over the build's pid ns
          appPid=$(grep -- '-claude-desktop-app-pid$' "$paths")/bin/claude-desktop-app-pid
          caps=$(unshare --user --map-user=1000 --keep-caps "$appPid" grep -E '^Cap(Eff|Amb):' /proc/self/status)
          [[ $(grep -c ':\s*0*$' <<<"$caps") == 2 ]] || { echo "the app keeps capabilities: $caps" >&2; exit 1; }
          # And when it can, in a pid ns that user namespace owns: the app at its pid, and neither it nor the shell
          # that started it and waits for it (app-run.sh, its parent) with a capability left (L4)
          got=$(unshare --user --map-user=1000 --keep-caps --pid --fork --mount --mount-proc "$appPid" \
            bash -c 'echo "pid $$"; grep -HE "^Cap(Inh|Prm|Eff|Amb):" /proc/self/status "/proc/$PPID/status"' 2>/dev/null)
          [[ $(head -n1 <<<"$got") == "pid 100" ]] || { echo "the app isn't at its pid: $got" >&2; exit 1; }
          [[ $(grep -c "^/proc/1/status:Cap" <<<"$got") == 4 && $(grep -c ':\s*0*$' <<<"$got") == 8 ]] ||
            { echo "the app or the script that waits for it keeps capabilities: $got" >&2; exit 1; }

          args=$(grep -- '-bwrap-args\.json$' "$paths")
          # The args as consecutive elements of bwrap's argv
          has() { jq -e '. as $a | $ARGS.positional as $p | any(range(length); $a[.:. + ($p | length)] == $p)' --args -- "$@" <"$args" >/dev/null; }
          need() { has "$@" || { echo "bwrap args lack: $*" >&2; exit 1; }; }
          need --unshare-net
          # nixpak adds it when pasta (the netns setup's slot) is off, and it wins over --unshare-net
          ! has --share-net || { echo "bwrap args share the host's network" >&2; exit 1; }
          need --bind-try /srv/project /srv/project
          need --ro-bind-try /srv/docs /srv/docs
          need --ro-bind-try /srv/hidden /srv/hidden
          need --bind-try /home/alice/.local/share/claude-desktop/nix /nix
          # The store dir on its own, after /nix, so the sandbox can't rename it
          need --bind-try /home/alice/.local/share/claude-desktop/nix/store /nix/store
          jq -e 'index("/nix") < index("/nix/store")' "$args" >/dev/null || { echo "bwrap args bind /nix/store before /nix" >&2; exit 1; }
          need --bind-try /srv/claude /home/alice/.claude
          need --dev-bind-try /dev/kvm /dev/kvm
          need --dev-bind-try /dev/nvidiactl /dev/nvidiactl
          need --dev-bind-try /dev/nvidia0 /dev/nvidia0
          need --dev-bind-try /dev/nvidia-modeset /dev/nvidia-modeset
          for d in /dev/kvm /dev/nvidiactl; do
            (( $(jq --arg d "$d" '[.[] | select(. == $d)] | length' "$args") == 2 )) || { echo "bwrap args bind $d twice" >&2; exit 1; }
          done
          # The gpu feature: nixpak's gpu, /dev/dri and the drivers at /run/opengl-driver
          need --dev-bind-try /dev/dri /dev/dri
          jq -e '. as $a | any(range(length); $a[.] == "--ro-bind-try" and ($a[. + 1] | type == "string" and endswith("-graphics-drivers")) and $a[. + 2] == "/run/opengl-driver")' \
            "$args" >/dev/null || { echo "bwrap args lack the graphics drivers at /run/opengl-driver" >&2; exit 1; }
          # and the host's /etc/egl, whose link to NVIDIA's external platforms resolves to those drivers in the sandbox
          egl=$(jq -r '. as $a | range(length) | select($a[.] == "--ro-bind-try" and $a[. + 2] == "/etc/egl") | $a[. + 1]' "$args")
          [[ $egl == /nix/store/*-etc/egl ]] || { echo "bwrap args lack /etc/egl from the store: $egl" >&2; exit 1; }
          [[ $(readlink "$egl/egl_external_platform.d") == /run/opengl-driver/share/egl/egl_external_platform.d/ ]] ||
            { echo "$egl/egl_external_platform.d doesn't link to /run/opengl-driver" >&2; exit 1; }
          # After the /tmp tmpfs, the uid filled in by nixpak's launcher
          has --tmpfs /tmp || { echo "bwrap args lack the /tmp tmpfs" >&2; exit 1; }
          jq -e '. as $a | (index("--tmpfs") + 1) as $t | any(range($t; length); $a[.:. + 3] == ["--dev-bind-try",
            "/home/alice/.local/share/claude-desktop/tmp-scratchpad", {type: "concat", a: "/tmp/claude-", b: {type: "uid"}}])' \
            <"$args" >/dev/null || { echo "bwrap args lack the scratchpad bind after the /tmp tmpfs" >&2; exit 1; }

          # The files, in the FHS env's bwrap, the directory before the file in it. What they reference is in the closure
          fhs=$(grep -P -- '-claude-desktop-[^/]+-bwrap$' "$paths")
          dir=$(grep -nP -- '^\s*--ro-bind /nix/store/[^/ ]+-other /etc/agent-sandbox-test$' "$fhs") || { echo "the FHS env lacks the directory's bind" >&2; exit 1; }
          file=$(grep -nP -- '^\s*--ro-bind /nix/store/[^/ ]+-hello /etc/agent-sandbox-test/hello$' "$fhs") || { echo "the FHS env lacks the file's bind" >&2; exit 1; }
          (( ''${dir%%:*} < ''${file%%:*} )) || { echo "the file's bind comes before its directory's" >&2; exit 1; }
          hello=$(<"$(grep -oP -- '--ro-bind \K\S+' <<<"$file")")
          [[ $hello == ${lib.getExe pkgs.hello} ]] || { echo "the file holds $hello" >&2; exit 1; }
          grep -qxF -- "${pkgs.hello}" "$paths" || { echo "what the file references is not in the closure" >&2; exit 1; }
          ! grep -qF /srv/off "$fhs" || { echo "the FHS env binds the disabled file" >&2; exit 1; }

          # The work launcher: its own state dir, app ID and MAC, ~/.claude in its home, its own .desktop file
          [[ $(ls $work/bin) == claude-desktop-work ]] || { echo "work has more than its wrapper: $(ls $work/bin)" >&2; exit 1; }
          # A launcher's config, which its wrapper runs the Go launcher with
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
          # The launchers' slices: the app as a unit of the launcher's in its own, the broker and its calls as units of
          # their own there. The app's unit runs nixpak's launcher, waiting for the app's ready line, with a splash
          jq -e '.appId == "com.anthropic.Claude.work" and .sandbox == "claude-desktop-work" and .app == "Claude"
            and .homeDirs == ["/home/alice/.local/share/claude-desktop-work/home"]
            and .storeRootsLink == "claude-desktop-work-store-roots" and .slice == "claude\\x2ddesktop\\x2dwork.slice"
            and .unit == "claude-desktop-work-app.service" and (.nixpakLauncher | test("^/nix/store/[^/]+-nixpak-"))
            and .ready == "agent-sandbox: ready" and .relaunch == 75 and (.splash[0] | endswith("/bin/sandbox-splash"))
            and .splash[1] == "--title=Claude (work)"' "$wcfg" >/dev/null || { echo "work's launcher config: $(<"$wcfg")" >&2; exit 1; }
          jq -e '.slice == "claude\\x2ddesktop.slice" and .sandbox == "claude-desktop" and .permissions == null
            and any(.splash[]; test("^--agent-logo=/nix/store/.+/share/icons/hicolor/256x256/apps/claude-desktop\\.png$"))
            and any(.splash[]; test("^--logo=/nix/store/[^/]+-orbit-landskab-farve\\.svg$"))
            and any(.splash[]; test("^--logo-dark=/nix/store/[^/]+-orbit-landskab-farve-negativ\\.svg$"))' \
            "$dcfg0" >/dev/null || { echo "the default launcher's config: $(<"$dcfg0")" >&2; exit 1; }
          # The asar prints the ready line once one of its windows is visible, loaded or shown
          grep -qaF '!w.isVisible()||(d=!0,o("agent-sandbox: ready"+String.fromCharCode(10)))};require("electron").app.on("browser-window-created"' "$asar" ||
            { echo "the asar lacks the ready line" >&2; exit 1; }
          # Its app.relaunch, run against a fake app: it starts nothing and answers true, and the app exits with the
          # relaunch status at the quit event, however it goes down, but not before it asked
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
          # The sandbox's systemd --user's units: its timers and path unit wanted, the units option's too, none of
          # systemd's own sockets
          units=$(grep -- '-claude-desktop-user-units$' "$paths")
          for u in timers.target.wants/claude-desktop-store-gc.timer timers.target.wants/claude-desktop-scratchpad-prune.timer \
            paths.target.wants/claude-desktop-store-gc.path default.target \
            agent-sandbox-test.service timers.target.wants/agent-sandbox-test.timer; do
            [[ -e $units/$u ]] || { echo "the user units lack $u: $(ls -R "$units")" >&2; exit 1; }
          done
          [[ ! -e $units/sockets.target.wants ]] || { echo "the user units want systemd's sockets" >&2; exit 1; }
          # What the launcher writes in its home, confined to the directories in HOME_DIRS
          workState=$(grep -- '-claude-desktop-work-state-inner$' "$workClosure/store-paths")/bin/claude-desktop-work-state-inner
          for line in \
            "readonly DOT_CLAUDE=/home/alice/.local/share/claude-desktop-work/home/.claude" \
            "readonly CONFIG=/home/alice/.local/share/claude-desktop-work/home/.config/Claude/claude_desktop_config.json"; do
            grep -qxF -- "$line" "$workState" || { echo "work's state script lacks: $line" >&2; exit 1; }
          done
          # The permissions MCP server's host commands: what the sandbox may call, not what runs on the host
          workMcp=$(grep -oP '^readonly MCP_SERVERS=\K\S+' "$workState")
          jq -e '.[0].name == "vm" and .[0].commands.shot.result == "image/png" and (.[0].commands.shot | has("run") or has("consent") | not) and (.[0] | has("consent") | not)' \
            "$(jq -r '.permissions.args[2]' "$workMcp")" >/dev/null || { echo "work's MCP host commands are off" >&2; exit 1; }
          # The default launcher's ~/.claude is bound from /srv/claude, its ~/.config/Claude from the host's
          jq -e '.homeDirs == ["/home/alice/.local/share/claude-desktop/home", "/srv/claude", "/home/alice/.config/Claude"]' \
            "$dcfg0" >/dev/null || { echo "the default launcher's homeDirs are wrong" >&2; exit 1; }
          # The name netns-netkit derives the addresses from
          # nixpak's bwrap, the launcher's mode subid, whose --net names it; the FHS env's, mode parent, has no --net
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
            '- `/home/alice` (rw, from `/home/alice/.local/share/claude-desktop-work/home`)'; do
            grep -qxF -- "$line" "$doc" || { echo "work's environment.md lacks: $line" >&2; exit 1; }
          done
          ! grep -qF -e /srv/project -e /home/alice/.claude "$doc" || { echo "work's environment.md has the default launcher's binds" >&2; exit 1; }
          # On work, only the two features that are on with the network
          [[ $(awk '/^## / { on = $0 == "## Features"; next } on && /^- /' "$doc" | grep -oP '^- `\K[^`]+' | paste -sd' ') == "notifications open-uri" ]] ||
            { echo "work's environment.md lists other features than notifications and open-uri" >&2; exit 1; }
          # Every launcher has the stores: the core's, the app's, its own
          fhs=$(grep -P -- '-claude-desktop-[^/]+-bwrap$' "$workClosure/store-paths")
          store=$(grep -oP -- '--ro-bind \K\S+(?= /etc/agent-sandbox/core\.memo$)' "$fhs") || { echo "work's FHS env lacks the core's store" >&2; exit 1; }
          appStore=$(grep -oP -- '--ro-bind \K\S+(?= /etc/agent-sandbox/app\.memo$)' "$fhs") || { echo "work's FHS env lacks the app's store" >&2; exit 1; }
          for s in "$store" "$appStore"; do
            grep -qxF "$s" "$workClosure/store-paths" || grep -qxF "$(dirname "$s")" "$workClosure/store-paths" || { echo "work's closure lacks $s" >&2; exit 1; }
          done
          for line in '-- nix-store/pragmas --' 'filter=topic=agent-sandbox component=nix environment.container=agent-sandbox' 'topic=agent-sandbox # The agent sandbox: sandboxes for AI agents on NixOS (orbit-online/agent-sandbox), what they let through, what they keep, how they run things'; do
            grep -qxF -- "$line" "$store" || { echo "$store lacks: $line" >&2; exit 1; }
          done
          # Neither injects nor types what the launcher's injects: memo takes an attribute from the last store that types it
          ! grep -qxF -e '-- store/values/dynamic --' -e '-- store/values/static --' -e 'environment.container=string' -e 'environment.app=string' "$store" "$appStore" ||
            { echo "a shared store injects or types environment" >&2; exit 1; }
          grep -qxF 'filter=topic=agent-sandbox aspect=build environment.app=claude-desktop' "$appStore" || { echo "$appStore lacks its build memo" >&2; exit 1; }
          launcherStore=$(grep -oP -- '--ro-bind \K\S+(?= /etc/agent-sandbox/launcher\.memo$)' "$fhs") || { echo "work's FHS env lacks the launcher's store" >&2; exit 1; }
          for line in 'environment.container=string' 'environment.app=string' 'environment.container=agent-sandbox' 'environment.app=claude-desktop' 'filter=topic=agent-sandbox component=filesystem environment.container=agent-sandbox' '- `/srv/work` (rw, MCP)'; do
            grep -qxF -- "$line" "$launcherStore" || { echo "$launcherStore lacks: $line" >&2; exit 1; }
          done
          # The core's store, which every app shares: nothing of an app's in it
          ! grep -qi -e claude-desktop -e 'claude desktop' -e '@app@' "$store" || { echo "$store names an app" >&2; exit 1; }
          # work has the permissions broker: its grant directory read-only at /run/permissions, its config, the daemon
          # started by the wrapper; the default launcher has none of it
          workArgs=$(grep -- '-bwrap-args\.json$' "$workClosure/store-paths")
          jq -e 'any(.[]; . == "/run/permissions")' "$workArgs" >/dev/null &&
            jq -e '. as $a | any(range(length); $a[.] == "--ro-bind-try" and $a[. + 2] == "/run/permissions")' "$workArgs" >/dev/null ||
            { echo "work's bwrap args lack the read-only /run/permissions" >&2; exit 1; }
          ! jq -e 'any(.[]; . == "/run/permissions")' "$args" >/dev/null || { echo "the default launcher binds /run/permissions" >&2; exit 1; }
          # Without the gpu feature: no /dev/dri, NVIDIA node, drivers or /etc/egl, and no drivers in the closure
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
            and .denied == ["/home/alice/.local/share/claude-desktop", "/home/alice/.local/share/claude-desktop-work",
              "${"$"}{XDG_RUNTIME_DIR}"]
            and .folders == [{path: "/srv/notes", rw: false}] and (has("plugins") | not)
            and .sockets == [{name: "agent", description: "an agent", path: "$XDG_RUNTIME_DIR/agent.sock", bounding: {}}]
            and .grants == [{capability: "agent", params: {}}, {capability: "vm", params: {vm: "win11"}},
              {capability: "port", params: {protocol: "tcp", port: 8081}}]
            and .netnsNetkit == "/run/wrappers/bin/netns-netkit"
            and .commands == [{name: "vm", description: "a VM", consent: {title: "use the VM"}, exclusive: false,
              bounding: {vm: {type: "string", description: "the VM"}}, commands: {shot: {description: "a screenshot",
              consent: "Take screenshots", arguments: {}, result: "image/png", timeout: "PT1M", run: ["/srv/shot"]}}}]
            and (.overview.network | startswith("Its own network namespace"))
            and any(.overview.binds[]; .path == "/home/alice" and .src == "/home/alice/.local/share/claude-desktop-work/home" and .rw)
            and .overview.devices == [] and (.overview.features | map(.name)) == ["notifications", "open-uri"]
            and (.overview.dbus["org.freedesktop.portal.Desktop"] | (.call | length) == 5 and .broadcast == ["org.freedesktop.portal.Settings.SettingChanged@/org/freedesktop/portal/desktop"]
              and .versions == {"org.freedesktop.portal.FileChooser@/org/freedesktop/portal/desktop": 1} and (has("policy") | not))
            and any(.overview.implicit[]; . == "Sockets: Wayland")
            and all(.overview.implicit[]; startswith("GPU") | not)' "$pcfg" >/dev/null || { echo "work's broker config: $(<"$pcfg")" >&2; exit 1; }
          # No live D-Bus layer: no proxy takes rules from the broker, and no system-bus proxy or /run/dbus
          for a in "$args" "$workArgs"; do
            ! jq -e 'any(.[]; . == "/run/dbus")' "$a" >/dev/null || { echo "$a binds /run/dbus" >&2; exit 1; }
          done
          # The proxy's argv: the bus address, the socket, the module's config and --filter (nixpak adds --fd=3); work's
          # config, without a tray, the portal's rules, as its overview shows them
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
          # Each launcher's app ID names its .desktop file, the only one it installs, its StartupWMClass and its
          # windows' app ID, which Electron takes from desktopName (an asar stores its files as they are): the
          # portal names the app's notifications by the ID in /.flatpak-info, and gnome-shell drops them unless
          # <ID>.desktop exists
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
          # The default launcher's package: its wrapper alone in bin, none of nixpak's, and the app's icons
          [[ $(ls ${sandboxed}/bin) == claude-desktop ]] || { echo "the default launcher's bin: $(ls ${sandboxed}/bin)" >&2; exit 1; }
          [[ -e ${sandboxed}/share/icons/hicolor/256x256/apps/claude-desktop.png ]] || { echo "the default launcher lacks the icons" >&2; exit 1; }
          [[ ! -e $work/share/icons ]] || { echo "work installs the icons" >&2; exit 1; }
          same_id ${sandboxed} claude-desktop "$paths" com.anthropic.Claude
          same_id $work claude-desktop-work "$workClosure/store-paths" com.anthropic.Claude.work
          # The default launcher keeps the claude:// handler and upstream's actions, and lacks the Permissions action
          d=${sandboxed}/share/applications/com.anthropic.Claude.desktop
          for line in 'Name=Claude' 'Exec=claude-desktop %U' 'Name=New chat' 'Name=New shell'; do
            grep -qxF -- "$line" "$d" || { echo "$d lacks: $line" >&2; exit 1; }
          done
          grep -qx 'MimeType=x-scheme-handler/claude;x-scheme-handler/agent;' "$d" ||
            { echo "$d lacks the claude:// or agent:// handler" >&2; exit 1; }
          # The wrapper's prelude: the new-agent link as a new Claude Code session, everything else as it came
          got=$(bash -c "$prelude"'
          printf "%s\n" "$@"' _ 'agent://new?q=a%20b&x=1' 'agent://new/?q=c' 'agent://other?q=d' claude://claude.ai/new --shell)
          [[ $got == $'claude://code/new?q=a%20b&x=1\nclaude://code/new?q=c\nagent://other?q=d\nclaude://claude.ai/new\n--shell' ]] ||
            { echo "the prelude gave: $got" >&2; exit 1; }
          ! grep -q '^Name=Permissions$' "$d" || { echo "the default launcher has the Permissions action" >&2; exit 1; }
          # Its actions run the launcher by name, as its Exec does: a cached .desktop file keeps running the current one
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

    # The stand-in app built next to Claude Desktop: its launchers' packages hold their wrapper alone and a .desktop
    # file the core wrote, none of the stub's (which lack Actions=, two of them), the default one the icons; its
    # environment doc, rendered from the stores, has every memo, its own start memo first; the stores hold each memo
    # once, the core's store nothing of an app's
    stand-in =
      let
        si = (withStandInCfg { } { }).config.home-manager.users.alice.agent-sandbox.stand-in;
      in
      pkgs.runCommand "stand-in-check"
        {
          default = si.build.package;
          work = si.launchers.work.build.package;
          doc = si.build.environment.doc;
          file = si.build.environment.file;
          coreStore = ../home/sandbox/environment.memo;
          appStore = "${dirOf si.build.environment.file}/environment.memo";
        }
        ''
          [[ $(ls $default/bin) == stand-in && $(ls $work/bin) == stand-in-work ]] ||
            { echo "bin: $(ls $default/bin) $(ls $work/bin)" >&2; exit 1; }
          # The app's prelude, ahead of the launcher with the arguments it rewrote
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
          # The doc: imported by the one bound at the stand-in's path, the core's part filled in for it
          grep -qxF "@$file" $doc || { echo "$doc doesn't import $file" >&2; exit 1; }
          for line in '# Your environment' '## The stand-in' '`.stand-in` in the home.' \
            'Never widen the sandbox (binds, D-Bus rules, sockets, env, tokens) without'; do
            grep -qxF -- "$line" "$file" || { echo "$file lacks: $line" >&2; exit 1; }
          done
          grep -qxF '## Stand-in notes' "$file" && grep -qxF '## Home' "$file" || { echo "$file lacks the sections that load by topic" >&2; exit 1; }
          [[ $(grep -m1 '^## ' "$file") == '## The stand-in' ]] || { echo "$file doesn't open with the stand-in's start memo" >&2; exit 1; }
          ! grep -qi -e claude-desktop -e 'claude desktop' "$file" || { echo "$file names Claude Desktop" >&2; exit 1; }
          # Each section once across the stores, the core's naming no app
          (( $(cat $coreStore $appStore | grep -cxF -- '-- home-survives/pragmas --') == 1 )) || { echo "Home isn't in one store" >&2; exit 1; }
          grep -qxF -- '-- home-survives/pragmas --' $coreStore || { echo "the core's store lacks Home" >&2; exit 1; }
          grep -qxF -- '-- stand-in-notes/pragmas --' $appStore || { echo "the stand-in's store lacks its notes" >&2; exit 1; }
          [[ $(grep -c '/pragmas --$' $appStore) == 2 ]] || { echo "the stand-in's store holds more than its own two memos" >&2; exit 1; }
          grep -qxF 'topic=stand-in # The stand-in app' $appStore || { echo "the stand-in's store lacks its doc" >&2; exit 1; }
          ! grep -qi -e claude-desktop -e 'claude desktop' -e stand-in $coreStore || { echo "the core's store names an app" >&2; exit 1; }
          touch $out
        '';

    # Paseo built next to Claude Desktop, with the broker on and a launcher work: the app root (its version the
    # package's, each launcher's app ID, index.js against a fake Electron), the launch command, the wrapper's prelude,
    # the .desktop files, the doc bound where Claude Code reads it and Codex's system config, the state script's paths,
    # its home step run for alice with her home in the build's directory (paseo-home.sh), Paseo's defaults for a fresh
    # home as v0.18.0's source has them, and no agent CLI on the default PATH
    paseo =
      let
        work = paseo.launchers.work;
        vars = paseo.build.stateVars;
        # The same Paseo for alice with her home where the build may write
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
          INITIAL = vars.PASEO_INITIAL;
          codexConfig = paseo.files."/etc/codex/config.toml".source;
          prelude = paseo.build.wrapperPrelude;
          buildState = inBuild.build.state;
          homeTest = ./paseo-home.sh;
          upstreamConfig = "${inputs.paseo}/packages/server/src/server/persisted-config.ts";
        }
        ''
          fail() { echo "paseo: $*" >&2; exit 1; }
          # The app root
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

          # The launch: Paseo's packaged Electron on the app root, no argument but --no-sandbox; the doc bound for
          # Claude Code, directly and through its managed memory file
          init=$(grep -- '-paseo-init$' $appClosure/store-paths)
          grep -qF "$paseoPkg/libexec/paseo-desktop/paseo-electron $root --no-sandbox" $init || fail "$init doesn't run the app root"
          grep -qF -- "--ro-bind $doc /etc/claude/environment.md" $app/bin/paseo || fail "the doc isn't at /etc/claude/environment.md"
          claudeMd=$(grep -oP -- '--ro-bind \K\S+(?= /etc/claude-code/CLAUDE.md)' $app/bin/paseo) || fail "no /etc/claude-code/CLAUDE.md"
          [[ $(<$claudeMd) == '@/etc/claude/environment.md' ]] || fail "$claudeMd: $(<$claudeMd)"
          grep -qxF "@$file" $doc || fail "$doc doesn't import $file"
          for line in '# Your environment' '## The Paseo sandbox' '## Paseo' 'launcher with a state dir of its own on the host: `~/.local/share/paseo`'; do
            grep -qxF -- "$line" $file || fail "$file lacks: $line"
          done
          ! grep -qi 'claude desktop' $file || fail "$file names Claude Desktop"

          # The .desktop files and the wrappers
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

          # The state script's paths
          inner=$(grep -- '-paseo-state-inner$' $stateClosure/store-paths)/bin/paseo-state-inner
          h=/home/alice/.local/share/paseo/home
          for line in "readonly PASEO_CONFIG=$h/.paseo/config.json" "readonly CLAUDE_JSON=$h/.claude.json" \
            "readonly MCP_SERVERS=$SERVERS"; do
            grep -qxF -- "$line" $inner || fail "$inner lacks: $line"
          done
          ! grep -qi codex $inner || fail "$inner writes something of Codex's"
          jq -e 'keys == ["permissions"]' $SERVERS >/dev/null || fail "the servers: $(<$SERVERS)"

          # Codex's system config, bound where Codex reads it: the servers and the doc, whole and without frontmatter
          grep -qF -- "--ro-bind $codexConfig /etc/codex/config.toml" $app/bin/paseo || fail "no /etc/codex/config.toml"
          python3 -c '
          import sys, tomllib
          c = tomllib.load(open(sys.argv[1], "rb"))
          assert set(c) == {"developer_instructions", "mcp_servers"}, c.keys()
          assert set(c["mcp_servers"]) == {"permissions"} and set(c["mcp_servers"]["permissions"]) == {"command", "args"}, c
          d = c["developer_instructions"]
          assert d.startswith("# Your environment\n"), d[:80]
          assert "\n## Binds\n" in d and "\n## Paseo\n" in d and "\n## PATH\n" in d, "a part missing"
          ' $codexConfig || fail "Codex's config: $(<$codexConfig)"

          # The wrapper's prelude: a relative directory made absolute, everything else as it came
          mkdir -p cwd/proj && cd cwd
          got=$(bash -c "$prelude"'
          printf "%s\n" "$@"' _ proj . /abs paseo://h/s/agent/a --shell file-or-nothing)
          [[ $got == "$PWD/proj"$'\n'"$PWD"$'\n/abs\npaseo://h/s/agent/a\n--shell\nfile-or-nothing' ]] || fail "the prelude gave: $got"
          cd ..

          # Paseo's defaults for a fresh home, as v0.18.0 writes them: ours stand in for them. Compared with the literal
          # handed to PersistedConfigSchema.parse, not with what Paseo writes (the schema's output, which may add
          # defaults); the two are equal at v0.18.0
          node -e '
            const src = require("fs").readFileSync(process.argv[1], "utf8");
            const m = src.match(/DEFAULT_PERSISTED_CONFIG = PersistedConfigSchema\.parse\((\{[\s\S]*?\n\})\) as PersistedConfig;/);
            if (!m) throw new Error("no DEFAULT_PERSISTED_CONFIG");
            console.log(JSON.stringify(Function("return " + m[1])()));
          ' $upstreamConfig >upstream.json
          jq -e --slurpfile d $DEFAULTS '. == $d[0]' upstream.json >/dev/null || fail "Paseo's defaults: $(<upstream.json)"

          INNER=$(grep -oP '^readonly COMMAND=\K\S+' $buildState/bin/paseo-state) bash $homeTest

          # No agent CLI on the default PATH: the consumer adds them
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
