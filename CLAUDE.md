# agent-sandbox

Sandboxes for AI agents on NixOS: an agent's desktop app under nixpak (bubblewrap), with its own network namespace
on a netkit pair isolated by eBPF, its own single-user Nix store, and an environment doc for the agent running inside.
The sandbox is a core that knows no app; an app is a descriptor and a few modules on it. The apps are Claude Desktop
and Paseo.

## Layout

- `nix/home/sandbox/`: the core, every app's Home Manager module (`default.nix`, with a diagram of the sandbox's
  namespaces at the top), a function `{ inputs }: app: <module>` of the app's descriptor (its fields at the top of
  `default.nix`: `name`, `appId`, `displayName`, `agent`, `description`, `environmentPath`, `environment` and
  `modules`) to the module `agent-sandbox.<app>`. Nothing in it names an app but examples. Its options configure
  the default launcher; `launchers.<name>` adds sandboxes next to it with the same
  options, each starting from the module's defaults alone, with its
  own state dir, app ID, addresses and name. A sandbox's name, `<app>[-<launcher>]` (`sl.sandboxOf`, `ids.sandbox`),
  is what its wrapper, state dir, units, slice and journald namespaces are named by, and what the helpers
  (netns-netkit, sandbox-hooks) and the broker know it by; at most 47 characters (`sandboxNameMax`, set by the broker's
  sockets), so a launcher name gets what the app's name leaves. `shared.nix` (keyed, imported once however many
  apps): `agent-sandbox.launcherModules`, and the internal `agent-sandbox.sandboxes`, every sandbox of every app,
  which the NixOS module reads, the apps' state dirs and app pids come from, and no two of which may share a name. All
  apps' launchers share `$XDG_RUNTIME_DIR/agent-sandbox/` (`sl.runtimeDir`). Each launcher, the default one included,
  is a `submoduleWith` of the same feature modules and the app's, which take `launcherName` (null for the default one),
  Home Manager's config as `hm` and the shared helpers of `lib.nix` as `sl` (`sl.app` the descriptor), and meet in the
  internal `build` options
  (`build.nix`: store roots, nixpak config, FHS bwrap arguments, the launcher's JSON config (`cmd/launcher`), the
  `.desktop` actions, assertions, and what the app fills: `app`, its FHS env built with `fhsEnvArgs`, `pathPackages`,
  `homeDirs`, the state script's `stateHome`, `stateVars` and `stateInputs`, `reservedMcpServerNames`, the names of the
  features' and the app's own MCP servers, `appArgs`, ahead of the caller's on every start, `desktop`, the keys of the
  `.desktop` file the core writes for each launcher (never upstream's; nothing of nixpak's own launcher lands on PATH),
  `wrapperPrelude`, bash the launcher's wrapper runs ahead of the launcher, which may rewrite its arguments,
  `environmentBind`, how the environment doc lists a bind, and `coreBinds`, the core's own; `build.environment` gives
  the app the doc, whole and in parts). An app module builds on `sl`'s helpers: `fhsAppOf` and `fhsEnvOf` (the app in
  the core's FHS env), `keepInHome`, `hostBindOf`, `boundHomeDirsOf` and `hostPathOf` (what it keeps in the home, a
  read-only bind of it the host's alone, never among the directories the state script writes). The ready line is the
  app's to print. The core's sections of the environment doc are a memo store every app shares (no app's name in
  them), an app's own sections a store of its own. What lets a launcher reach outside the sandbox is set under its `permissions`
  options (`docs/permissions.md`, The options of a launcher), each an attrset where an entry may need overriding:
  from the start `binds` and `devices` (`options.nix`), `bus` (`dbus.nix`) and `network` (`network.nix`), on request
  `commands`, `sockets`, `folders` and `grants` with `broker.enable` (`permissions.nix`). The modules:
  `options.nix` (the general options), `mcp.nix` (`mcpServers.<name>` of the type of Home Manager's
  `programs.mcp.servers.<name>`, where the modules that run the sandbox's own servers (`permissions-broker.nix`, an
  app's) define them field by field at `mkDefault`, and `mcp.nix` fills in `programs.mcp.servers` the same way, all
  but the names of those servers, `build.reservedMcpServerNames`, which `default.nix` keeps out of
  `programs.mcp.servers`; their transform as Home Manager's clients get it, without the switched-off ones, in `build.mcpServers`, which the app hands its agents; the
  assertion on an entry without a command), `core.nix` (nixpak's config, the binds every
  launcher starts with, the confined state script), `fhs.nix` (what the core adds to the app's FHS env: `/etc`,
  `/run/current-system/sw`, the store again at `/nix-root` as a chroot store's root, without the tmpfs buildFHSEnv puts on
  `etc/` of its glibc), `environment.nix` (the environment doc at the app's `environmentPath`, and memo), `network.nix`,
  `store.nix`, `theme.nix`, `dbus.nix` (and the features `notifications`, `open-uri` and `tray`), `permissions.nix` with `permissions-broker.nix` and `permissions-checks.nix`,
  `features.nix` (`features.<name>`: an `enable`, a `description` and a `note`, and a body of `permissions`
  definitions merged in while it is on; the module's `notifications` and `open-uri` (they add the portal's Notification and OpenURI to the bus rules, and
  their `enable` follows `permissions.network.enable` unless set; while one is off the proxy refuses its calls, and `xdg-open` says so), and `kvm`, `audio`,
  `gpu`, `cuda`, `tray`, `keep-awake` and `request-send`, all off; `gpu` switches nixpak's `gpu` in `core.nix` (`/dev/dri`, the host's graphics drivers
  bundled at `/run/opengl-driver`, among the store roots only then) and binds NVIDIA's nodes if present, `fhs.nix` takes
  the host's `/etc/egl` (nixpkgs' nvidia module links `egl_external_platform.d` there into `/run/opengl-driver`, so
  it resolves to the bundled drivers; NVIDIA's EGL looks for its Wayland, GBM and X11 platforms there alone), and the
  `hardware.graphics` assertion holds only while a launcher has it on; `cuda` binds `/dev/nvidia-uvm` if present and
  needs `gpu`, asserted;
  the ones that are on listed in the broker's overview and in `sandbox-environment.md`),
  `request-send.nix`, and `launch.nix` (the launcher, the app's unit, the `.desktop` file). Modules in
  `agent-sandbox.launcherModules` join them on every launcher of every app, for a plugin's own options. The app ID,
  `<appId>[.<name>]` (`com.anthropic.Claude[.<name>]`), also names the launcher's `.desktop`
  file, its `StartupWMClass`, the asar's `desktopName` (its windows' app
  ID) and the Permissions window's `--app-id`: the portal names the app's
  notifications by the app ID, and gnome-shell drops them unless a `.desktop`
  file of that name exists. The default launcher's is upstream's, so its
  `.desktop` file keeps upstream's name and stands in for upstream's. Each runs its
  sandbox as a unit in a slice of its own, the sandbox's name escaped (`claude\x2ddesktop[\x2d<name>].slice`)
  (escaped, as a `-` nests one slice in another): the launcher, `cmd/launcher` (`launcher start`, behind a
  generated bash wrapper that expands the sandbox's environment from the caller's), starts `launcher supervise` as
  `<sandbox>-app.service` there with the caller's environment, `Type=notify`, `Delegate=yes` and
  `DelegateSubgroup=supervisor`, and returns once supervise says the app is up or why it isn't (the result file),
  which it prints. The launcher's bwrap (`launcher bwrap`, mode subid, nixpak's bwrap) lays out
  the cgroups below it: nixpak's launcher and the host side in `supervisor/`,
  the sandbox in `sandbox/app/`, its cgroup namespace rooted at `sandbox/`
  (at most 64 cgroups, 4 deep, capped on the unit's cgroup, out of its reach),
  which it sees alone at `/sys/fs/cgroup`: writable when the host's cgroup2 has
  `nsdelegate`, bound read-only with a warning in the journal otherwise, which a
  cgroup2 mount of its own in nested namespaces gets around inside its subtree
  (`cgroupBind` in `bwrap.go`, README State and maintenance). The re-entries (`claude://`, `--shell`) join `sandbox/app/`;
  `app-pid.sh`, the FHS env's run script, sets the app's pid with the FHS env's CAP_CHECKPOINT_RESTORE and execs into
  `app-run.sh` without it, which forks the app at that pid and then starts the sandbox's `systemd --user` in
  `sandbox/user/` (with the host's systemd, its units from `build.userUnits` in a curated dir, `fhs.nix`; no bus, its
  units get the session bus): timers for the store GC and the scratchpad prune, and the scopes the sandbox runs heavy
  jobs in with a memory limit and a CPU weight (50 against `app/`'s 100: `sandbox/` gets the `cpu` controller where the
  unit has it, which systemd's `user@.service` delegates, and `cpuset` with the NixOS module's `delegateCpuset`). Each launcher's slice has `CPUWeight=50`, between
  `app.slice`'s 100 and `background.slice`'s 30 (`default.nix`), with `X-SwitchMethod=keep-old` and
  `RefuseManualStop=true` so a switch never stops it and the app with it. The broker and its host command calls are units in
  the slice too, as is subid-broker (`hostUnits` in `helper.go`). Logs go to two journald namespaces per
  launcher, which the NixOS module runs (`ids.journal` and `ids.sandboxJournal` in `lib.nix`): the host side's
  (supervise, the broker, subid-broker and the D-Bus proxy, through `systemd-cat`, with `internal/journal`'s priority
  prefixes), whose files the sandbox reads and whose sockets it doesn't get, and the sandbox's (its sockets bound in,
  supervise's pump of nixpak's output), so the sandbox can neither forge nor flood the host side's
  (`models/journal.als`). Then
  `environment.memo`, the core's memo store of what the agent knows of the sandbox, which `environment-render.sh`
  renders with the app's into the default `environmentFile`, which `/etc/claude/environment.md` in the sandbox
  imports, every memo. `environment.nix` binds the stores in every sandbox, at `/etc/agent-sandbox/core.memo`,
  `app.memo` and `launcher.memo`, the launcher's own store (its binds, features, PATH and `environmentText`); a
  consumer's memo config lists `/etc/agent-sandbox/*.memo`, and gives the launcher memo's package and config. Only the
  launcher's store injects (`environment.container=agent-sandbox`, `environment.app`), and every memo of the others
  filters on one of them. A
  memo's `@heading` annotation is its section in the renders; `<app>` and `<appId>` in a memo are filled in there. Then the module's scripts (`*.sh`; `store-gc.sh` and
  `scratchpad-prune.sh` go on the sandbox's PATH, run by its `systemd --user`'s timers). The modules load them with `lib.nix`'s `script` helper: Nix values
  arrive as readonly variables ahead of the script, which names its inputs
  with `: "${VAR:?}"` at the top.
  What the host does in the sandbox's home and store, which the sandbox can
  write and plant links in, goes through `state.sh`, run by `confine.sh`
  (`<sandbox>-state`) in a bwrap holding only its closure and
  the directories named: links there resolve within that view. The app's part of its `home` step comes ahead of the
  script as the function `app_home` (`build.stateHome`), which merges a config the app or the sandbox writes too
  through `merge`: replaced only when the command succeeded, otherwise left as it was with a warning, which the
  launcher logs, and the launch goes on.
- `nix/home/claude-desktop/`: Claude Desktop, one app: `default.nix` (its descriptor, which
  `homeModules.claude-desktop` imports, making `agent-sandbox.claude-desktop`), `app.nix` (its `package`, the asar
  `patch-asar.sh` patches (the ready line, the tray icon, the notification backend, `notify.js` next to the session
  manager's chunk and required from main, `app.relaunch` exiting with `lib.nix`'s `relaunchStatus` at the quit event, starting nothing), the FHS override through the core's `fhsEnvArgs`, the default launcher's `~/.claude` and
  `~/.config/Claude` binds, `claude_desktop_config.json` merged at each launch, `claude.sh` on PATH, the default launcher handling `claude://` and
  the new-agent link `agent://new?q=PROMPT`, which its `wrapperPrelude` makes `claude://code/new?q=PROMPT`, the splash's
  agent logo), `mcp.nix` (its own MCP servers in `mcpServers`: `filesystem`, `claude-code`), and its memo store, `environment.memo`, beside the core's.
- `nix/home/paseo/`: Paseo (`packages.paseo-desktop`), the other app: `default.nix` (its descriptor, which
  `homeModules.paseo` imports, making `agent-sandbox.paseo`; app ID `sh.paseo.Paseo`, the broker's agent "Paseo"),
  `app.nix` (its `package`, the app root it runs from, `package.json` with the package's version and the launcher's
  app ID as `desktopName`, and `index.js`: the ready line, `app.setDesktopName` stubbed, the app root taken out of a
  second instance's command line, the new-agent link `agent://new?q=PROMPT` taken out of the first instance's and a
  second one's (up to a `--`) and, once a window is up, asked in a dialog showing the prompt, a Start for each provider
  enabled and ready (`provider ls --json`; the CLI has no default provider), creating the agent with it
  through Paseo's CLI on this app root (`run --no-wait --json --provider`, `daemon status --json` for the server) and opening it
  through `open-url` with Paseo's agent link, then Paseo's `main.js`; the app in the core's FHS env as `paseo-electron <app root>
  --no-sandbox`, nothing of Paseo's in that env; no `appArgs`, asserted, as Paseo takes only an absolute directory and
  a `paseo://h/<server>/agent/<agent>` link and runs as its CLI on any other argument; its `wrapperPrelude` making a
  relative directory absolute; the `.desktop` keys with `x-scheme-handler/paseo` and `x-scheme-handler/agent` on the default launcher; the splash's
  agent logo), `agents.nix` (what the agents Paseo runs get: `/etc/claude-code/CLAUDE.md`, Claude Code's managed
  memory file, importing the doc at `environmentPath`, `/etc/claude/environment.md`, unless
  `claudeCode.environmentImport` is off; `/etc/codex/config.toml`, Codex's
  system config, a layer below the user's, with `build.mcpServers` as `mcp_servers` and the
  doc inlined as `developer_instructions`; the servers for `~/.claude.json`), `home.sh` (their part of the state
  script's `home` step, each file through `merge`: `~/.paseo/config.json` from Paseo's defaults for a fresh home,
  `config-defaults.json`, with dictation off where unset, also in a `~/.paseo` bound read-write; `~/.claude.json`'s
  servers, an entry that still is what the module wrote (recorded in the home) the module's, any other the user's,
  which wins a name; left alone when bound as a file; config.json's `plugins` likewise from `plugins.nix`, by the
  path the module wrote, the entry's `enabled` the user's once it landed, `pluginsEnabled` true where unset while the
  launcher has a plugin; the consumer's `initialSettings` over Paseo's defaults on a fresh home and, in a file that
  exists, only into keys it lacks), `plugins.nix` (`plugins.<id>`: Paseo plugins from the store as directory entries,
  the only kind Paseo's config holds, the ID as Paseo's config takes it, asserted), `settings.nix` (`initialSettings`:
  settings of config.json that fill only what the file doesn't set, so Paseo's own changes stay the user's; no
  `daemon.auth`, which would put the password in the store, and no `plugins`, asserted), and `environment.memo`. No launcher binds anything of the host's
  home, the default one neither.
- `nix/nixos/sandbox.nix`: the NixOS module, `nixosModules.agent-sandbox`, the host side of every app's sandboxes:
  it reads each Home Manager user's `agent-sandbox.sandboxes` and runs two journald namespaces per sandbox. Installs the
  `netns-netkit` wrapper (`cap_net_admin` and `cap_bpf`, setgid `sandbox-uplink` through `permissions`, as the wrapper
  module keeps setgid to wrappers without capabilities; anyone may run it, the helper refuses callers outside `users`)
  when any Home Manager user enables an app's module, and asserts they're in `users` and have a subuid and
  subgid range.
- `nix/nixos/hooks.nix`: `agent-sandbox.hooks.start` and `.stop`, root-owned hooks (store paths, each with the
  capabilities it declares) that every launcher runs at those phases through `sandbox-hooks`, as
  `<hook> <phase> <uid> <sandbox>`; `sandbox.nix` imports it. The group `sandbox-hooks` comes with a sandbox user, hooks or not, so consumers can give it files a hook
  will read before they configure one. Only with hooks and a sandbox user: `/etc/agent-sandbox/hooks.json` and the
  `sandbox-hooks` wrapper,
  whose capabilities are the union of what the hooks declare (`+ep`, none without), setgid `sandbox-hooks` through
  `permissions` as netns-netkit is.
- `nix/nixos/network.nix`: the host side of the sandbox network on netkit, which `sandbox.nix` imports and
  enables (the internal `agent-sandbox.network.enable`) when a user enables the sandbox. It asserts Linux 6.8 or later
  (netkit programs need 6.7, bpffs' `uid` and `gid` options 6.8), runs einat-ebpf (`nix/packages/einat`, the `einat`
  input built with NAT66) as `sandbox-einat.service` (DynamicUser, CAP_BPF, CAP_NET_ADMIN and CAP_PERFMON alone, its
  config written at start by `sandbox-uplink einat-config` as `ExecCondition=`, so the unit skips without an uplink,
  which einat refuses), and `sandbox-uplink.service` (user and group
  `sandbox-uplink`, CAP_BPF and CAP_NET_ADMIN, `PartOf` einat, `Type=notify`), mounts a bpffs of its own at
  `/run/sandbox-uplink` (`sandbox-uplink:sandbox-uplink`, 1770: bpffs makes its root sticky; `/sys/fs/bpf` belongs to
  root alone), lets sandbox-uplink write `/proc/sys/net/ipv{4,6}/conf` past `ProtectKernelTunables`, and keeps dhcpcd,
  NetworkManager and systemd-networkd (when enabled) off the netkit primaries (`sbx-*`). When a physical NIC (or a
  listed uplink, by its final `NAME`) appears, udev restarts `sandbox-einat-reload.service`, a oneshot that restarts
  einat when the config it would get differs or einat isn't running (failed, skipped, or stopped). `agent-sandbox.network.uplinks` lists the uplinks; by default they're
  found at each start: the physical NICs, each as the bridge or bond it is enslaved to. A NixOS switch that changes
  the store paths of einat or sandbox-uplink restarts them, which drops the NAT state: running sandboxes lose their
  open connections, new ones work. LAN hosts with addresses in 169.254.100.0/22 lose contact with the host, as `pre`
  drops sources there. Cilium coexists: its `cil_from_netdev` and `cil_to_netdev` attach with tcx at the tail and end
  the chain (`TC_ACT_OK`), so `post` and `egress` sit right after einat, ahead of it (`attach.go`), and the primaries
  get no IPv6 link-local address (`pair.go`), so its device auto-detection skips them. Cilium may rewrite the source
  port einat chose when it collides with its own NAT (its range 32768-65535 holds the range of einat), which is rare.
- `cmd/sandbox-uplink/`: the uplink programs and their loader (`sandbox-uplink --help`). `uplink.bpf.c` (dual
  MIT/GPL, built by the package with clang, its store path linked in as `main.object`): on the tcx ingress of each uplink
  `pre` ahead of einat (drops sources and destinations in the sandbox blocks; copies mDNS responses without a VLAN
  tag, QR set from and to port 5353 (the UDP header and the DNS flags pulled into the linear part where a driver left
  them in a fragment, `bpf_skb_pull_data`), on the uplink of their family in `gateways` alone, where the queries
  leave (the map pinned before the programs load, `openSandboxes`), to the egress of each primary in the pinned `mdns` map, `skb->mark` 0x5a6d0002
  for the copies and back to what it was after, with `bpf_for_each_map_elem`; marks what passes in `skb->cb[0..1]`,
  which einat leaves alone) and
  `post` right after einat (a marked packet to a registered sandbox address goes to its netkit peer with
  `bpf_redirect_peer`; an unmarked, VLAN-tagged or unregistered one to the sandbox blocks is dropped), and on tcx egress `egress`
  right after einat (drops sandbox sources). All three pull the IP header into the linear part first
  (`bpf_skb_pull_data`) and drop a frame shorter than it. `uplinks.go` finds the uplinks (physical NICs of type 1, Ethernet and
  Wi-Fi, as their master when enslaved to a bridge or bond; none is no error)
  and writes the einat config (NAT44 and NAT66 of the sandbox blocks alone, ports 61000-63999, fe80::/10 and fc00::/7
  never external, hairpinning off), `attach.go` loads the programs twice (tcx refuses one twice on a hook, and a move attaches the other instance before it detaches the old link), pins their links as `<program>-<uplink>` (the dots of the uplink as colons: bpffs refuses names with a dot; taking
  over the links of an earlier run with the new program) and every half second puts them back in place: `pre` at the head,
  which einat takes whenever it attaches (restart, link up), `post` and `egress` right after the einat program,
  tolerating programs of others after them, and on a device that changed. Reading the name of a program takes
  CAP_SYS_ADMIN, so einat is the program that came to the head of the hook when it attached (`einatProg`), and at
  start the last program of another ahead of `post` or `egress`, or with those not attached yet the first one: a
  program of another at the head then is taken for einat until einat attaches again. einat attaching revises that
  guess, since it sits where it attached: right after `pre` once that is back at the head, and at the head of tcx
  egress. Without it a first round that found Cilium alone (at the tail, before einat starts: a host where
  Cilium attaches at boot) kept `post` and `egress` behind Cilium, which ends the chain, so replies reached the NIC
  and never the sandbox. `vm-uplink` attaches its stand-ins with one at the head, so the unit tests of `einatProg`
  cover the hook that holds Cilium alone. While einat is away `post` and
  `egress` stay put. The links stay
  pinned when it stops, so the guards stay. `mdns.go`: the mDNS groups joined on each uplink it attaches to, so the NIC
  (its multicast filter) and IGMP or MLD snooping switches let the responses in. `sandboxes.go`, after each round: the ifindexes of the uplinks in the pinned
  `uplinks` map and per family the uplink with the default route of the lowest metric, its gateway, and the source
  (the first IPv4 address, the IPv6 link-local one) and MAC of mDNS queries in `gateways`
  (both 0640), forwarding back on `sbx-*` netkit primaries where a change of `all.forwarding` reset it, and the
  registrations (in `mdns` too) and pin dirs of primaries that are gone (a launcher that crashed), and primaries without
  pins for 30 seconds (an `up` killed in between). `internal/uplink`: what it shares
  with the per-launcher helper (below).
- `go.mod`, `cmd/`, `internal/`: one Go module for the Go helpers below,
  each in `cmd/<binary>`, with `internal/` for what they share (`proc`: the
  pid behind a pidfd and whether it still runs; `hookout`: what the splash shows of a hook that failed). Their packages in
  `nix/packages/<binary>/` build it with `subPackages`, from a source
  filtered to `go.mod`, `go.sum`, the binary's directory (its own `internal/`
  packages included) and the `internal/` packages it uses, each with its own `vendorHash` (Go vendors only what the
  binary imports). permissions-window has a module of its own, so miqt's cgo
  and Qt stay out of the others' closures.
- `cmd/launcher/`: the launcher (`launcher --help`), one binary for the user's entry and the app's unit:
  `main.go` (arguments, the config `launch.nix` writes), `enter.go` (`--permissions`, `--shell`, the re-entry into the
  running app through nsenter after joining its cgroup, the unit started and its result, Ctrl-C or a hangup while it
  starts stopping the unit, a launch while the unit runs without a sandbox (it starts, or shows an error) handing
  supervise the caller's `XDG_ACTIVATION_TOKEN` in a file and SIGUSR1 to bring the splash to the front, or saying so
  without one, as from a terminal), `supervise.go` (the unit:
  the sandbox's state and store prepared, nixpak's launcher run with its output pumped to the journal and a tail
  kept, the app's ready line ending the splash and sending READY=1, a failure shown with the host side's warnings and
  the sandbox's last entries (or the tail without them), the splash's Abort
  stopping nixpak's launcher (SIGTERM, SIGKILL after 5 s) and the start, shown for at least a second), `relaunch.go`
  (the app exiting with the config's `relaunch` status once it was up: supervise exits with it, no error shown, the
  unit's `RestartForceExitStatus=` starts the whole sandbox again after `ExecStopPost=`, since a relaunch inside it
  couldn't take the app's pid back; supervise leaves that run the vars file and a marker,
  `$XDG_RUNTIME_DIR/agent-sandbox/<unit>.relaunch`, which drops the caller's arguments; that status before the app
  was up is a failed start, status 1), `store.go` (the
  closure copied into the sandbox's store through `confine.sh`, its progress from the export stream's bytes against
  the NAR sizes), `theme.go` (the portal's colour scheme as the sandbox's GTK theme, live), `splash.go` (the
  splash's process and its JSON lines), `progress.go` (the start's steps, from supervise and the markers the host
  side's helpers log, `Step step=<name>` from bwrap's helper and the proxy's `Listening`, and the bar estimated from
  the durations to each step that supervise logs as `Started` once the app is up, the medians of the last 5 launches),
  `dns.go` (the resolv.conf of the sandbox: the `nameservers` option, or else `Manager.DNSEx` and `Domains` of resolved,
  or `DnsManager.Configuration` of NetworkManager without resolved, read on the system bus without activating either, with
  the default-route uplinks from `netns-netkit uplinks`; written in place through `resolv` of the state script, before
  nixpak's launcher runs, once more a second after it subscribed and again a second after each PropertiesChanged of
  either, their owners changing or a route event, when the content changed (of resolved only `Manager.DNSEx` emits
  `PropertiesChanged`: `Domains` and `DefaultRoute` of a link are `EmitsChangedSignal("false")`, so a change to those
  alone waits for the next change of the servers, route event or launch); a read that fails other than with the
  service absent keeps the file and is tried again after 5 s, the system bus and the route subscription are subscribed
  to again when they close; a warning in the namespace of the host side when empty; with `permissions.network.enable` off
  an empty file, nothing followed and no warning; on the same changes the default routes of the running sandbox,
  `sandboxRoutes` of `helper.go`), `resolvconf.go` (what
  the sandbox gets: servers on port 53 of those uplinks, global ones the host routes through them or that are public,
  never `vpn` entries of NetworkManager, loopback, link-local, multicast or host-local addresses, deduplicated, and
  the search domains of the same links, routing-only ones and any that isn't LDH labels of at most 253 characters
  out. Split DNS goes too, servers and search domains: a scope of resolved that serves its routing domains alone,
  which resolv.conf has no way to say, so the sandbox would send every query there. That is a link whose
  `DefaultRoute` is false (`linkDefaultRoute` of `dns.go` reads it per link of a server, `GetLink` then the property;
  a link gone meanwhile counts as one), an entry of NetworkManager with a routing domain other than `~.`, and, ours
  rather than how resolved routes queries, the global scope with such a routing domain: CoreDNS of k3s on `10.44.0.10`
  for `~k3s.internal` (ops-cluster of secoya/nixos-workstation) sits on a load-balancer address Cilium holds in eBPF on
  the host, which no sandbox reaches, and the route lookup can't tell because the kernel has no route for it)
  and `startlog.go` (journalctl on the two namespaces: following the host side's from the start on, the history, a
  failure's logs). On the host, `launcher bwrap` and its helper log into the host side's namespace themselves
  (`hostLog`), not into nixpak's launcher's output, which supervise pumps into the sandbox's. The app prints the ready line (`lib.nix`'s `readyLine`) from a hook
  `patch-asar.sh` adds: the first time one of its windows is visible once its page loaded or when it's shown (not
  `ready-to-show`, which skips a window shown at creation, as the app's main window is, and not gated on
  `isLoading()`, which a frame still loading keeps true), through stdout's write as it was at startup. `bwrap.go`, `helper.go` and `maps.go`: `launcher bwrap`, the bwrap
  that nixpak (mode subid) and the FHS env (mode parent) run, which maps a range of ids into bwrap's user namespace:
  it starts itself as `bwrap-helper` with bwrap's info and block pipes, then execs into bwrap; the helper writes the
  maps once bwrap made the namespace (killing bwrap and its child when they fail), lays out the cgroups and on the host
  sets up the network (`--net`: `netns-netkit up`, then its addresses, `lo` and `eth0` up and the default routes in N,
  through `nsenter --keep-caps` and `ip -batch`: `sandboxRoutes`, a default route of each family that
  `netns-netkit uplinks` names an uplink for, the other removed, as the netns of the sandbox is the user's and
  netns-netkit has no CAP_SYS_ADMIN to enter it), then with `--hooks` `sandbox-hooks start` (the NixOS module's start
  hooks, with or without a network), then the launcher's `permissions.network.hooks` in N as its owner, in the order of their names (they and `ip` with an
  empty environment: the helper's own is the sandbox's, whose PATH may name directories the sandbox writes), then the warnings,
  before it passes bwrap's info on to nixpak, whose pasta slot is a
  no-op that only keeps the netns. The unit of the app runs `netns-netkit down` as `ExecStopPost=` (`enter.go`),
  however it ends. With `permissions.network.enable` off (`network.nix`) neither: no `--net`, so the netns keeps the `lo` bwrap
  brings up, and `network` false in the launcher config.
  The unit of the app runs `sandbox-hooks stop` as `ExecStopPost=` too when the NixOS module has hooks (`hooks` in
  the launcher config). `warn.go`: what the sandbox starts without (`sandbox-hooks start` exiting 3 or refusing, a
  `permissions.network.hooks` hook failing) goes from bwrap's helper to supervise over
  `$XDG_RUNTIME_DIR/agent-sandbox/<unit>.warn` on the host, and the helper holds the start until supervise answers:
  once the user chose Continue on the splash, at once without a splash or when nothing listens.
  `TimeoutStartSec=infinity` lets the start wait. Each warning carries a detail, the report of the hook that failed
  (`hooks.go`: `sandbox-hooks start`'s stdout, or a network hook's name, exit and last lines of output through
  `internal/hookout`), which the splash shows in the box of the launcher's lines beneath the warning.
  `internal/sandbox`: finding a launcher's running
  sandbox from nixpak's instance info (`Find`, which the broker pins) and the app's main process in it (`AppPid`).
- `cmd/netns-netkit/`: the setcap helper that joins the netns of a sandbox to the host by a netkit pair
  (`netns-netkit --help`): `main.go` (the commands, through `internal/caller`'s checks), `addr.go` (the
  addresses, from a hash of uid and sandbox name, past those on the host and the registered ones, and the name of the
  primary, `sbx-<uid in base 36>-<hash of the sandbox name>`), `pair.go` (the pair, L3, both ends policy drop, the
  peer `eth0` made in the sandbox netns; host routes to the addresses and forwarding on the primary) and `bpf.go`
  (loading `netkit.bpf.c`, attaching and pinning, the registration, port grants: `grant`, `revoke`, `revoke --all`
  for the cleanup of the broker, `addr`, the addresses of the running sandbox, which port grants report, and `uplinks`,
  the ifindexes in `gateways`, which the launcher picks DNS servers by and can't read itself). `netkit.bpf.c` (dual MIT/GPL,
  built by the package with clang, with its mDNS code in `mdns.bpf.h` and what it shares with `uplink.bpf.c` in
  `internal/uplink/uplink.bpf.h`): `peer` (`BPF_NETKIT_PEER`: VLAN-tagged packets dropped, multicast and broadcast
  dropped (with the constant
  `mdns`, which `up --mdns` sets, an mDNS query copied first by `query_out` out of the uplink in `gateways`: from its
  address and MAC of that uplink in `gateways` and port 5353, the QU bits cleared over at most 128 labels and questions, none copied
  past that, through `bpf_skb_load_bytes`; no GSO packet, nor one with bytes past its IP length, nor one with an
  authority or additional section; `MDNS_RATE` (10 a
  second) after `MDNS_BURST` (20), a GCRA in the unpinned `limits` map), any source but the
  sandbox addresses dropped, link-local destinations and the ULA, CGNAT and public metadata addresses of AWS, GCP, OCI, Scaleway, Alibaba and Azure dropped,
  `bpf_fib_lookup` with `tot_len` 0; local delivery only
  for a recorded flow that `primary` renewed within `IDLE_TCP` (an hour) or `IDLE_SHORT` (2 minutes, UDP and after a
  FIN of the host) while its port is still in `ports`, never a TCP SYN without ACK (TCP whose header isn't whole in
  the linear part has no ports, so it reaches no flow), and UDP only to a host socket
  connected to the sandbox address and port (`bpf_sk_lookup_udp`); out with `bpf_redirect_neigh` through the einat
  uplink in `gateways` alone (another einat uplink, the subnet of a second NIC, dropped), a next hop without a
  neighbour entry (`BPF_FIB_LKUP_RET_NO_NEIGH`) other than the gateway at `NEIGH_RATE` (16 a second) after
  `NEIGH_BURST` (64), and what the host routes through any other device (a full-tunnel VPN, a bridge) through the
  uplink in `gateways` to its gateway (with no gateway there, a default route on the link, to the destination as its
  own next hop, outside the neighbour limit: a known limit); everything else dropped, never `NETKIT_NEXT`) and
  `primary` (`BPF_NETKIT_PRIMARY`: no VLAN tag, only packets of a socket of the owner of the sandbox
  (`bpf_get_socket_uid`, the uid in the `sandbox` map), sent by the host itself, over TCP or UDP to a granted
  port; a flow starts only with a TCP SYN without ACK or a datagram of a connected UDP socket (`bpf_sk_fullsock`,
  `BPF_TCP_ESTABLISHED`), recorded in the LRU `flows` map, and anything else of the host passes only on a recorded
  flow, renewing its time in place (the FIN mark sticks until the next SYN; a TCP RST deletes the flow), and with
  `mdns` the mDNS responses `pre` copied in, by their mark, which the
  primary keeps for it (`NETKIT_SCRUB_NONE`, `pair.go`) and the program clears with the priority). Without CAP_PERFMON the verifier refuses variable offsets into packets and
  pointers picked between map values, so the programs read no IPv4 options and compare both sandbox addresses.
- `internal/caller/`: what the privileged helpers (netns-netkit, sandbox-hooks) check about their caller before
  anything: `caller.go` (the caller in group `users`, which the setgid wrappers can't limit; the sandbox name, `SandboxName`) and
  `netns.go` (`OpenNetns`: the process belongs to the caller, by pidfd, and its netns to a user namespace below the
  one of the caller, owned by the caller uid right below; opened with the real gid as fsgid, which the ptrace check
  compares).
- `cmd/sandbox-hooks/`: the setcap helper that runs the NixOS module's hooks (`sandbox-hooks --help`), the one
  entrypoint for privileged work of consumers: `main.go` (the phases, `start <pid>` and `stop`, what the caller names
  checked through `internal/caller` before anything runs), `config.go` (`/etc/agent-sandbox/hooks.json`, decoded
  strictly: the phases, absolute paths, capabilities by name; the file and each hook a regular file of root, links
  followed: only root writes `/etc` and `/nix/store`, so nothing above them is checked) and `run.go` (each hook as
  `<hook> <phase> <uid> <name>` on one locked thread: the wrapper's group as real, effective and saved gid, as bash
  drops an effective gid other than the real one; per hook its declared capabilities alone as inheritable and
  ambient, others cleared; an empty environment, `/`, stdin `/dev/null`, its output on stderr through a pipe that keeps
  its last lines (`internal/hookout`; a process it leaves holding the pipe gets a second, then the pipe closes), the
  netns of the sandbox on fd 3 for start, a process group of its own killed after 30 s; every hook runs, a failed one
  makes exit 3 and a report on stdout: its name without the store hash, why, and the last 20 lines of its output, at
  most 4 KiB, which the launcher's splash shows).
- `cmd/subid-broker/`: the Go helper that writes uid and gid maps for
  user namespaces inside the sandbox, and its `newuidmap`/`newgidmap` shims
  (`subid-broker --help`). The launcher's bwrap, which nixpak and the FHS env run, maps the user's subuid
  range in and starts it as a unit, `<sandbox>-subid.service`, a transient unit in the launcher's slice
  with `BindsTo=` the app's unit (`hostUnits` in `helper.go`), so it logs as a unit of its own and stops with the app.
- `cmd/dbus-proxy/`: the Go D-Bus proxy that replaces xdg-dbus-proxy
  (`docs/permissions.md`, D-Bus), taking nixpak's argv and its rules from a
  JSON config, the module's `permissions.bus` option, which the module passes as
  `--config` through nixpak's `dbus.args` (`dbus-proxy --help`). The module hands it to nixpak as
  `pkgs.xdg-dbus-proxy` (the package links `bin/xdg-dbus-proxy` to it), so
  nixpak's launcher starts it as the session-bus proxy. Its packages in
  `cmd/dbus-proxy/internal/`, each auditable on its own: `wire` (reading
  messages and their file descriptors, bounded, parsing the header, decoding a
  body where needed, encoding, each side's write queue, and the budget of bytes
  and file descriptors the clients share), `sasl` (SASL toward both sides),
  `rules` (the config, decoded strictly, xdg-dbus-proxy's matching, the
  lookup of a name in the rules) and `judge` (one connection's state and its
  verdict on each message each way, without I/O: forward, drop or replace,
  and the proxy's own calls to the bus, the hold after Hello; one mutex over
  the unique names and the pending replies). Package main: `main.go`
  (arguments, `--fd`), `proxy.go` (listening, the accept loop, the peer's
  uid), `client.go` (a connection's goroutines, doing what the judge says)
  and `address.go` (bus addresses). Two packages for the tests only:
  `spec` (a model of the D-Bus specification written from it alone: names,
  signatures, a message's header and body, the SASL server, and the proxy's
  documented rules, config and verdicts on top) and `gen` (rapid generators from the
  specification's grammar and of configs, valid and near misses, and byte-level mutations).
- `cmd/permissions-broker/`: the Go daemon that grants the sandbox
  outside access while it runs, per `docs/permissions.md`, and the sandbox's
  `permissions` MCP server (`permissions-broker --help`). A launcher runs it
  with `permissions.broker.enable`, off by default: the launcher's supervise starts it as a
  user unit, nixpak binds its grant directory read-only at `/run/permissions`,
  and the launcher's bwrap (mode parent) asks it to share that mount before the FHS env's bwrap.
  Its own packages are in `cmd/permissions-broker/internal/`, each auditable on
  its own: `schema` (the JSON Schema subset
  arguments are checked against), `duration` (the ISO 8601 durations of leases
  and validities), `wire` (the protocol on request.sock and control.sock, and
  `Call`, its client side), `notify` (asking with a notification), `mcpserver`
  (the MCP server inside the sandbox, a client of request.sock, with a tool per
  host command), `hostcmd` (a host command's declaration: its checks, its free
  arguments, the consent's lines (a phrase each, shared by the commands that have
  it) and scope, what it reads on stdin), `hostsock` (what a
  host socket may not be, reaching one without links, the addresses in the grant
  directory), `mountinfo` (mountinfo files) and
  `mounts` (attach grants in the sandbox's mount namespace: the folders ceiling
  by path and identity, the helpers run through `nsenter` that clone a host path
  and join the sandbox's mount namespace only after their exec on the host's
  mounts, to share the grant directory and mount and unmount grants there, the
  grant's mount and the holders' scan; it takes the sandbox as an interface).
  Package main is the core, one concern per file: `main.go` (the arguments),
  `config.go` (the config, the capabilities loaded from it; its `agent` names who asks in the notifications and the
  window, "The agent" without it, the module's "Claude"), `run.go` (serving
  until the sandbox ends), `sockets.go` (listening, peer checks, the request and
  control handlers), `consent.go` (and the log of decisions), `leases.go` (and
  logind), `standing.go` (the standing grants from the config), `ports.go` (the port capability, through
  `netns-netkit`, which the module leaves out of the config with `permissions.network.enable` off: no port capability, a request
  for it refused as without a network), `views.go` (and
  opening the window), `overview.go` (the config's overview, with what the sandbox's mount table lacks), `types.go`, `clock.go` (the time and timers of leases and
  answers, which tests fake), `capability.go` (a capability, its parameters and
  summary), `kind.go` (what a capability's type adds, which the core calls into:
  its checks, a grant made live and ended, the consent's summary and scope, the
  list), `instances.go` (instances, the instance check and exclusive locks),
  `commands.go` (host command capabilities: bounding arguments, instance globs),
  `call.go` (a call: covered or asked, run as a transient unit, its output),
  `hostsockets.go` (listening at the host sockets' addresses), `splice.go`
  (connections to them, spliced under a grant), `refusal.go` (the categories a
  refused request or call names in its answer's `refused`), `sandbox.go` (finding and pinning the sandbox), `members.go` (its processes by
  user namespace), `folders.go` (the folders capability), `attach.go` (mounting,
  unmounting, cleanup) and `holders.go` (what still held ended grants). Each
  type's kind is in its type's file. Each `*_test.go` follows its file; tests
  that go through a grant stay with the core. The rapid state machines
  (`machine*_test.go`, and `live*_test.go`, which the VM test runs from this
  package's test binary) drive the core's internals, hence package main;
  `main_test.go` has `TestMain`, which runs the test binary as the helpers
  through `main()`, and the shared fakes.
- `nix/packages/permissions-window/`: the Permissions window (Go with miqt's
  Qt 6 bindings, and QML), a client of the broker's `control.sock`. miqt has
  no moc, so the QML talks to Go through a `QQmlPropertyMap`: state as JSON
  in, actions as JSON out (`window.go` holds the logic, `main.go` the Qt
  glue). `Permissions.qml` is the content, a tab each for the requests, the grants,
  the activity (calls and decisions) and the configuration, with its parts in files of their
  own: `TabPage.qml` (a tab's scrolling page), `Section.qml` (a heading and its part), `Card.qml` (a request's or a
  grant's box), `RequestRow.qml`, `GrantRow.qml`, `FieldRow.qml` (a name and its value in a box of its own, or a field
  to edit), `Quote.qml` (Claude's words beside a bar), `CallList.qml` (host command calls),
  `Badges.qml` and `Badge.qml`, `ReadOnlyText.qml` (selectable text), `CommandScope.qml` (what a host
  command grant covers: a line per consent phrase, Details collapsed beneath). `Preview.qml`, `preview.sh` and
  `preview-state.json` are the package's `preview` (`nix run .#permissions-window.preview -- --help`): the window
  against a mock broker with a sample state, live or as a screenshot, from a checkout's QML with `--qml`. The launcher opens it with
  `--permissions` and the `.desktop` file's "Permissions" action; the broker
  opens it on a notification's Options. Its wrapper sets Qt's plugin and QML
  paths to its own Qt's, Plasma's style and platform theme included: the
  host's may be another Qt. Where the compositor leaves decorations to the window (GNOME), they're Adwaita's
  (`qadwaitadecorations-qt6`, `QT_WAYLAND_DECORATION=adwaita` on the Permissions window), with a shadow. The package also builds `sandbox-splash` (`splash/`, `sandbox-splash --help`), the
  launcher's splash: the main logo (the `splash.logo` and `splash.logoDark` options, by default the Orbit logo copied into
  `nix/home/sandbox/assets/`, whose README says from where, and that the MIT licence doesn't cover it) under an "Agent
  Sandbox" title (in Lexend SemiBold, the brand's title font, from nixpkgs' `lexend`, which the wrapper passes as
  `--title-font`), the step and its progress with the agent's logo small at the right above the bar
  (`splash.agentLogo`, the app's icon), light or dark as the
  desktop is (the controls' palette too), and when the start fails why, the launcher's warnings ("From the launcher")
  and the app's last output, each in a box of its own, until the user closes it; JSON lines on stdin (`state.go`) drive it, `activate` with an xdg-activation token bringing the window to
  the front (Qt's `requestActivate` takes it from the environment). Its one button offers Abort after 10 seconds, which says
  "Aborting startup" at once and prints `abort` on its stdout for the launcher, and turns to Close once the start
  failed. A `warning` line shows the warning in place of the step with the button as Continue at once, which prints
  `continue`, and its `host` what failed in the "From the launcher" box beneath; the launcher ends it with an empty
  warning and host. SVG logos load through qtsvg; around them the clear space
  brand logos ask for, half the symbol's height.
- `nix/patches/`: patches to what the module builds from its inputs, each
  with a header saying why. `nixpak-launcher-reaper.patch` (meant for
  upstream, in `git format-patch` form below the header, without the mbox
  lines) keeps nixpak's launcher's child reaper off the children the launcher waits for itself,
  which it could reap first, so the launcher panicked with `waitid: no child
  processes`. The module applies it through `nixpakPkgs`, whose `callPackage`
  patches the package nixpak builds from its `launcher/`.
- `nix/home/sandbox/request-send.nix` and `cmd/request-send/`: the host commands `request-send` and
  `request-send-write` (README, request-send), the feature `features.request-send` on each launcher, with `origins` as its own option, a launcher
  module. `consent.title` and each command's `consent` are the user's words in the notification and the
  window: plain, for someone who isn't technical, without ranges (the window's Details show those from the schemas).
  The binary (`request-send --help`) sends one HTTP request per call: it reads the call, checks every argument again
  (the origin against the `--origin`s the module passes, each with its `--proxy` and `--ca`, the method against the
  scope's, the path, that origin and path make a URL on that origin, and the body), and sends through the origin's
  `--proxy` (CONNECT), TLS 1.3 to the proxy and to the origin, trusting only the origin's `--ca` for both: the proxy
  authenticates the request (kmsproxy presents the user's client certificate), so request-send holds no key and knows
  no CA layout. No redirects followed; the answer is refused over 8 MiB or when it isn't UTF-8. Exits 2 on what it
  refuses, 1 when sending fails.
- `nix/checks/`: the flake checks, see Testing. `execsites/` is a Go test package over the sources of every binary.
- `docs/permissions.md`: design of the permissions broker (declared host
  commands, host sockets at stable addresses, the Go D-Bus proxy).
- `scripts/nettest.sh`: reachability check, run inside the sandbox.
- `scripts/ns-inject-spike.py`: spike for binding host folders and device
  nodes into a running sandbox and detaching them, against two nested bwraps
  shaped like the sandbox's. Run inside the sandbox with a bwrap path; not
  part of the checks.

Flake outputs: `homeModules.claude-desktop`, `homeModules.paseo`, `nixosModules.agent-sandbox`,
`packages.<system>.netns-netkit`, `packages.<system>.sandbox-hooks`, `packages.<system>.subid-broker`,
`packages.<system>.dbus-proxy`, `packages.<system>.permissions-broker`, `packages.<system>.permissions-window`,
`packages.<system>.request-send`, `packages.<system>.launcher`, `packages.<system>.sandbox-uplink`,
`packages.<system>.einat`, and for CI
`legacyPackages.<system>.vm-loop-full` (see Testing).
Consumers import both modules and enable
the Home Manager one per user. The modules carry a `key`, so importing them
twice (nixos-workstation directly and through nixos-andsens' `apps`) is fine.

### Registering a sandbox with the uplink programs

The per-launcher helper registers each sandbox address so `post` delivers its replies, and removes it when the
sandbox ends (`internal/uplink`):

- The map: `/run/sandbox-uplink/sandboxes` (`uplink.SandboxesMap`), a `BPF_MAP_TYPE_HASH` of at most 1024 entries
  (two a sandbox: 512 sandboxes, 32 users at the limit of 16 each),
  owner and group `sandbox-uplink`, mode 0660, in a directory of mode 1770; no world access. Opening it takes the group
  alone (the wrapper of the helper made setgid `sandbox-uplink`): `kernel.unprivileged_bpf_disabled` stops creating BPF
  objects without CAP_BPF, not opening a pinned one, which the mode of the pin decides (`vm-uplink` checks both ways).
- Key: 16 bytes, the address in network byte order, IPv4 mapped into `::ffff:0:0/96` (`netip.Addr.As16`). One entry per
  address: the IPv4 /32 of the sandbox and its IPv6 /128 (the `peer` program drops every other source, so no other address
  of a sandbox gets an einat binding).
- Value: the ifindex of the netkit primary, a `uint32` in host byte order.
- The addresses come from the blocks the programs and einat know: `uplink.V4Block` (169.254.100.0/22) and
  `uplink.ULABlock()`, one ULA /48 per machine (`fd`, then 40 bits of HMAC-SHA256 keyed by the machine ID
  over the app ID of the package). A destination in these blocks that isn't registered is dropped.
- The name of the primary starts with `uplink.PrimaryPrefix` (`sbx-`), which `nix/nixos/network.nix` keeps dhcpcd and
  NetworkManager off.
- With `--mdns` (`permissions.network.mdns`, on by default with `permissions.network.enable`), the ifindex of the primary also goes in
  `uplink.MdnsMap`, `/run/sandbox-uplink/mdns` (key the ifindex, value 1, 0660 like the registration map), and the
  programs load with the constant `mdns`: pre copies mDNS responses to the primaries listed there, and only a
  `primary` with `mdns` passes them.
- netns-netkit pins the links and maps of each sandbox in `uplink.SandboxDir`, `/run/sandbox-uplink/<uid>-<sandbox>`
  (owner the user, group `sandbox-uplink`, 0770): `peer` and `primary` (the links), `ports` (granted ports,
  `protocol << 16 | port`), `flows` (LRU, the time of the last packet of the host and whether the host sent a FIN) and `sandbox`
  (0640, `uplink.Sandbox`: the two keys, the ifindex of the primary and the uid of the owner), which `down` and
  sandbox-uplink remove it by (sandbox-uplink reads it again right before). `up` refuses a uid with
  `uplink.MaxSandboxesPerUID` (16) sandboxes, such dirs and its `sbx-<uid in base 36>-*` primaries without one,
  counted and registered under an flock on `/run/sandbox-uplink/lock-<uid>` (a dir of the user, made on first use: bpffs holds no files), so two at once can't both pass and a stopped `up` holds back only its own user. The `peer` programs read `uplink.UplinksMap` and
  `uplink.GatewaysMap` (`uplink.Gateway`), whose shapes `netkit.bpf.c` repeats.
- sandbox-uplink, after every round of attaching, keeps the ifindexes of the uplinks with `pre`, `post` and `egress`
  attached in the `uplinks` map, which the `peer` programs redirect to, and per family the one with the default route
  of the lowest metric in the `gateways` map (its gateway, and the address and MAC mDNS queries leave from); turns
  forwarding back on where a change of `all.forwarding` turned it off on a primary; and removes the registrations
  whose primary is gone, the `mdns` entries whose ifindex names no primary, the pins of sandboxes whose primary
  is gone, and primaries that no pins named for `orphanGrace` (30 seconds, an `up` killed between creating the pair
  and pinning; its routes would squat addresses, which `up` takes as taken meanwhile) (`sandboxes.go`).

## Rules

- Module defaults only hold what the module can't work without (the app's
  paths, the `/etc` entries, the Nix store).
- The core (`nix/home/sandbox/`, `nix/nixos/`, `cmd/`, `internal/`) knows no app: what is an app's goes in its
  descriptor and modules, never an `if` on the app in the core. A name that must differ between sandboxes is built from
  the sandbox's name, `<app>[-<launcher>]`; one in the sandbox's own store or `systemd --user` from the app's. Machine- and user-dependent
  settings, such as extra binds, go in the consumer's config.
- The sandbox always gets its own netns, with a netkit pair unless `permissions.network.enable` is off (`lo` alone). There is no
  option to share the host's; the module asserts it.
- The eBPF checks on the pair assume the sandbox holds no CAP_NET_RAW or CAP_NET_ADMIN over its netns (bwrap drops
  them; a nested user namespace owns no netns `eth0` is in): no AF_PACKET socket on `eth0`, whose `PACKET_VNET_HDR`
  checksum offsets the programs don't check, and no change to the netkit device. `vm-launch` tests it ("the sandbox
  holds no CAP_NET_RAW or CAP_NET_ADMIN over its netns"); keep it so, and don't handle checksum offload in BPF instead.
- Gates and per-user opt-in live in the consumers.
- Privileged work of consumers goes through `sandbox-hooks` alone: it checks everything the caller names before any
  hook runs, and a hook gets nothing the caller controls past the checked uid, name and netns, and no capability it
  didn't declare. The caller is the user, whom the design trusts; the sandbox can't run it with privileges
  (no_new_privs). What a hook does with a device on the host, the sandbox mustn't be able to redo: a WireGuard device
  moved in keeps its UDP socket in the host netns, so the sandbox holding no CAP_NET_ADMIN over its netns (above) is
  what keeps it from setting endpoints there.
- `environment.memo` is what the agent inside the sandbox knows about it, the core's (`nix/home/sandbox/`, true of any
  app's sandbox, `<app>` and `<appId>` for what differs) beside the app's, and
  stays generic: consumers replace its render with `environmentFile`. A memo every
  session needs carries `session.phase=start`; every other one `topic=agent-sandbox` and the
  `component` (a part: network, systemd) or `aspect` (a concern: build, jobs) it's about, or the app's topic, each with `environment.container=agent-sandbox` or
  `environment.app=<app>`. Memos follow memo's conventions (`activity=authoring topic=memos`).
  Change it in
  the same commit as the behaviour it describes, and tell the user when a
  consumer's own copy needs the same change.
- Maintenance runs (store GC, scratchpad prune) are the user's: the module
  ships the scripts, the user's hooks run them.
- Anything that widens the sandbox (binds, D-Bus rules, sockets, env,
  devices) needs the user's go.
- A bind's source never lies where the sandbox writes the directory that holds it: bwrap follows a link at a source,
  so the next launch would mount what the sandbox put there. The module asserts it for `permissions.binds` and `permissions.devices`; a bind added
  elsewhere (nixpak's config, a feature module) needs the same look, as `/nix/store` beneath `/nix` got in `store.go`.
- No aliases for renamed options: the module is alpha, and its consumers move in the same change.
- Claude doesn't push. Commit locally; a human reviews and pushes.
- A Go file stays under about 400 lines, tests included, and holds one
  concern: longer files can't be audited.
- Commit subjects: `<area>: <Capitalised summary>`
  (`claude-desktop: Add opt-in /dev/kvm bind`).

## Testing

`nix flake check` runs everything below; CI runs it on a push. Before a commit, build the checks a change reaches
(`nix build .#launcher .#permissions-window`, whose builds run their tests, for the launcher and the splash;
`.#checks.x86_64-linux.paseo` for Paseo's `index.js`), not the whole run: a change to anything in the sandbox's
closure rebuilds the VM images and runs every VM part, about an hour. Run the VM parts a change is about (`vm-paseo`
for Paseo's launch, `vm-launch` for the network), and the whole run only for a change to how every sandbox starts or
is confined (the core's nixpak config, the launcher, the helpers, the NixOS modules). Inside
the Claude Desktop sandbox, run heavy jobs in a scope (`environment.memo`, `jobs-scope`), so going past the
limit kills the job, not the app or the desktop: `systemd-run --user --scope --unit=check -p MemoryMax=24G
-p MemorySwapMax=0 -p CPUWeight=50 -p OOMPolicy=kill -- nix flake check -L --max-jobs 4 --cores 4`, then
`systemctl --user stop check.scope` (at Nix's defaults, 32 jobs with every
core each, it can take the whole machine beside other test workers; at 4 and 4
it peaks at about 21 GiB), extended property runs with `-p MemoryMax=4G` (the
broker's at `RAPID_CHECKS=1000 RAPID_STEPS=100` peaks at about 1 GiB in one
process); `models/check` puts itself in such a scope with `MemoryMax=8G` in the sandbox (it peaks at about 1.1
GiB). The
checks are in `nix/checks/default.nix` and use a test NixOS system with both
modules and a user alice (the `home-manager` input exists only for it).

- `claude-desktop-eval`: nix-unit runs the flake's `tests` output, with every
  input passed in from the store. Run them directly with `ulimit -s 61440; nix run
  --inputs-from . nixpkgs#nix-unit -- --flake .#tests.x86_64-linux` (nix-unit keeps the shell's stack, and 8 MiB
  overflows). They
  check that the assertions hold, the notice of the removed `memo.enable`, the NixOS wrapper appears only when a user
  enables the module, setgid `sandbox-uplink`, the units of the sandbox network likewise (with dhcpcd and NetworkManager off
  `sbx-*`, and `uplinks` reaching both units and the udev rule), the users-group, subid, kernel (6.6 refused) and
  graphics assertions fire (`testGraphicsAssertion`: with `gpu` on the default launcher or another, not with it off on
  all), the cuda assertion (`testCudaAssertion`: `cuda` without `gpu` on the default launcher or another, not beside
  it or while off), the netns assertion fires when `sandbox`
  overrides `bubblewrap.network` or `pasta`, the `nameservers` assertion on what isn't an IPv4 or IPv6 address (an
  octet past 255, a newline, a prefix length), a launcher with `permissions.network.enable` off (no `--net` for its bwrap, `network`
  false in its config, the default launcher with both) and its assertion on standing port grants, the filesystem MCP roots,
  `extraPath` at the front of PATH, the GC and prune timers' frequencies (the defaults, a launcher's own
  calendar spec, `null` leaving the timer out, a value of two lines refused), the launchers' packages, the launcher
  name assertions (its characters, and its length at and past the cap, 32 for Claude Desktop: the sandbox name's,
  47, `sandboxNameMax` of `cmd/permissions-broker/socketpath_test.go`, which binds the broker's sockets at it, less
  `claude-desktop-`; `testSandboxNameMaxAgrees`: the module's, `cmd/launcher/warn_test.go`'s and the one
  `internal/caller` takes no name past are the same; the sockets bound by a path with the name in it, the varlink
  socket of the sandbox's journald namespace among them, none past 107 bytes at the cap and the longest at them), a
  second app (`testSecondApp`: a stand-in app on the core, declared in the checks alone with the stub app in the core's
  FHS env, next to Claude Desktop, each with a launcher work: no assertion fails, and the four sandboxes' names, state
  dirs, homes, scratchpads, units, slices, journal namespaces, app IDs, app pids and GC root links all differ, the NixOS
  module runs the stand-in's journal namespaces, netns-netkit gets each sandbox's name and its primaries differ;
  `testAppIdCollision`, `testAppName`: an app ID another app's sandbox has and an app name no sandbox name may start
  with refused; `testCrossAppState`: a bind of one app's state dir from another's sandbox refused both ways, and each
  app's broker denying every app's state dirs; `testMemoStoresTwoApps`: memo's stores with both apps on memo, the
  core's once and the stand-in's own; `testLockDirBind`: a bind of the broker's lock dir refused;
  `testSandboxNameCollision`: a stand-in app named `claude-desktop-work` refused beside Claude Desktop's launcher work),
  Paseo next to Claude Desktop (`testPaseo`: no assertion fails, the four sandboxes' names and ids differ, Paseo's
  launchers' app IDs, words and empty `appArgs`, its broker's agent; `testPaseoState`: the home step's paths in the
  sandbox's home, no host bind, a read-write bound source of `~/.paseo` in `homeDirs` and a read-only one not,
  `~/.claude.json` bound as a file left alone; `testPaseoPlugins`: each launcher's plugins at their store paths, a
  package or a store path alike, the switch as it lands, their file among the store roots, the record in the home;
  `testPaseoPluginAssertions`: IDs Paseo refuses, on the default launcher and work; `testPaseoInitialSettings`: each
  launcher's initial settings as their file has them, among its store roots, work's empty;
  `testPaseoInitialSettingsAssertions`: `daemon.auth` and `plugins` refused, on the default launcher and work; `testPaseoMcp`: the agents' servers, the managed memory file and
  Codex's system config; `testPaseoAssertions`: a remote MCP
  server or one named `paseo` on each launcher, app arguments, `APPIMAGE` and `PASEO_DESKTOP_WINDOW_CONTROLS` refused), the per-launcher netns assertion, the tray feature on two launchers at once,
  a launcher's MCP roots without `~/.claude`, and `programs.mcp.servers` in
  every launcher's MCP servers (disabled ones out, env files wrapped, none
  without `programs.mcp.enable`; `testMcpServersOverride`: a server of `programs.mcp.servers` and one of the sandbox's
  off on work, a field of each changed, the default launcher as filled; `testMcpServersAssertion`: a remote server
  unless off, an entry without a command, a misspelled name among them, and `programs.mcp.servers` with the names of
  the sandbox's own), the `permissions` MCP server only with
  `permissions.broker.enable`, the assertions on standing grants (only with the
  broker, of a host command or host socket it has or a port with its protocol and port, none of folders, each naming
  its entry of `permissions.grants` and none for one that is off; no host
  command or socket named `port`; `testStandingGrantParams`: no parameter its capability doesn't take, no value its
  bounding argument doesn't by type, enum, bounds and length, params an object, no two entries of one capability and
  params, a capability its entry's name unless set), the folders' paths (`testFolderPaths`: clean
  and absolute, at most one `*` and no `?` or `[`, one that is off not checked), what the broker's config gets of the attrsets
  (`testBrokerConfig`, through the internal `build.permissionsConfig`: the folders by path and the standing grants by
  name, in that order, without the ones that are off), the assertions on
  host commands (names, described
  arguments, results, and the consent's title and each command's phrase: present, one line, at most 80 characters,
  counted in UTF-8 characters: Danish of 46 and 80, CJK of 80 taken, of 81 refused; `testCommandAgreement`: instances
  on one bounding argument at most, a string, its glob one `*` without `?` or `[`, none on a free argument, a
  description and a `run` that isn't empty), a schema's keywords (`testSchemaKeywords`: one the broker doesn't read,
  `const` or a misspelt `maxlength`, refused in bounding and free arguments, in `items` and on a host socket, as is a
  schema without a type of the broker's, while every keyword it has passes),
  the assertions on host sockets (a
  name of their own of 80 characters at most, a path or one instances glob, a clean path, no D-Bus bus, systemd
  user manager, accessibility bus, `/proc` or `/var/run` path, `$XDG_RUNTIME_DIR` as a whole or launcher socket, nor a
  glob that could match one; `testSocketAgreement`: `~` alone, a variable past the leading `$XDG_RUNTIME_DIR`, no
  description and a glob that isn't one `*` without `?` or `[`, all of which the daemon refuses or reads as another
  path), the `permissions.bus` defaults (the portal's, with the `tray` feature the tray item's name at the
  launcher's pid and the watcher's, the user's rules merged in), the assertions on D-Bus rules (`sandbox`
  setting nixpak's `dbus.policies` or `dbus.rules`, a name the proxy refuses or one giving nothing, a rule it refuses
  and its caps: 64 names, 64 rules a list, 64 KiB of config, each at and past the cap),
  `agent-sandbox.hooks` (`testHooks`: the config and the wrapper with the union of capabilities, setgid
  `sandbox-hooks`, none without hooks or without a sandbox user, the group with a sandbox user alone, a path outside the store and an unknown capability
  refused), the launchers' `--hooks` only with start hooks, `hooks` in their config with any, and a launcher's
  `permissions.network.hooks` in its `--net` alone (`testLauncherHooks`), in the order of their names
  (`testNetworkHooksOrder`),
  and the assertions on binds that reach a launcher's
  state dir or `$XDG_RUNTIME_DIR` (`testStateBinds`), a read-only bind of a directory the app keeps in the home
  never among the state script's directories (`testReadOnlyHomeBind`), by another spelling of the path (an empty, `.` or `..`
  segment, a relative path) or through `/proc` or `/var/run` (`testBindSpellings`), the same on `permissions.devices`
  (`testStateDevices`), and on binds and devices whose source lies beneath a read-write bind's, the sandbox's home or
  its scratchpad (`testNestedBinds`: bwrap follows a link the sandbox put at a source; fine beneath a read-only bind,
  at the same source, beneath a disabled or another launcher's bind), a device that is off checked in neither; the features (`testFeatures`: the module's nine, all off except `notifications` and `open-uri`, which hold the portal's Notification and OpenURI rules and remove them when off; those two are on with the network and off without it unless set, and a setting wins either way; the tray turns on without a network too; and what `kvm`,
  `audio`, `gpu` (nixpak's `gpu`, the drivers among the store roots, NVIDIA's nodes, `/etc/egl` bound), `cuda` (`/dev/nvidia-uvm`), `tray` and `keep-awake` each add
  while on, an entry a feature adds turned off like any other;
  `testOwnFeatures`: a consumer's feature with an entry of every kind merged into the launcher it is on alone, a
  `mkForce` inside it kept, nothing of it while off, and the broker's overview listing the ones that are on;
  `testFeatureAssertions`: a feature that is on needs a name of letters, digits and `-`, a description, and both it
  and the note on one line, one that is off needs none, and a bind a feature adds is refused as the launcher's own). The test system imports both modules twice and has a launcher
  `work`.
- `claude-desktop`: builds alice's sandboxed app (the default launcher's package its wrapper alone in `bin` with the
  app's icons, the core's memo store naming no app; the patched asar and the
  `writeShellApplication` scripts check themselves while building) and checks
  its closure: the import of `environment.md` (in the closure, every
  memo rendered) and of another `environmentFile`, the binds (with their `src`), the scratchpad,
  the devices (`/dev/kvm` and `/dev/nvidiactl` once each, from the `kvm` and `gpu` features and `permissions.devices`), the features that are on (`gpu`, `kvm`, `notifications` and `open-uri` with their descriptions and notes; only `notifications` and `open-uri` for `work`) and PATH in `sandbox-environment.md`, the patched asar's tray
  icon (by the colour scheme, also on GNOME), the notification patch (on a
  4.x-shaped asar: the native backend never picked, an app with two such places
  refused), the notify hook (on 4.23118- and 5.1231-shaped asars: `notify.js` next to the session manager's chunk with its
  export, required from main, an app reaching the manager from two directories refused), nixpak's launcher the patched one (its reaper's `Start` in the binary, one launcher in each
  launcher's closure), nixpak's D-Bus proxy wrapper running our `dbus-proxy` (no
  xdg-dbus-proxy in the closure) with the bus address, the socket, `--config` and `--filter` as its argv for
  both launchers, work's config the portal's rules alone and its overview the same, and nixpak's
  `bwrap-args.json` (own netns, no `--share-net`, the binds, a module
  default overridden by its sandbox path, the devices' dev binds, `gpu`'s `/dev/dri`, the drivers at
  `/run/opengl-driver` and `/etc/egl` from the store with its link into them (the test system has the nvidia
  module's entry), the scratchpad's dev bind after
  the `/tmp` tmpfs, `/nix/store` bound after `/nix`; for `work`, without `gpu`, no GPU node, drivers or `/etc/egl` in its args or
  closure), the launcher's
  `homeDirs` in its launcher config and its state script's paths, `app-pid.sh` dropping ambient capabilities when it can't
  set the pid, and when it can (in a pid namespace of the check's own) the app at its pid with neither it nor
  `app-run.sh`, which waits for it, holding a capability, and the `files` in the FHS env's bwrap (a directory's
  bind before a file's in it, a disabled one left out, what a file
  references in the closure), the sandbox's user units (its timers and path unit wanted, none of systemd's own
  sockets). The launchers' configs, which their wrappers run the Go launcher
  with: their slices, work's app unit and nixpak's launcher, the ready line, the relaunch status, the splash with its
  title and the agent's logo from the unwrapped app, the asar's ready hook, its relaunch hook (taken from the asar
  and run in node against a fake app: true and nothing started, the status at the quit event after a relaunch, once
  however often it's asked, nothing before), its broker's
  slice. For `work`: its wrapper alone in `bin`, its app ID,
  `~/.claude` and the app's config in its home, its GC root link, the name
  netns-netkit gets, its `sandbox-environment.md` (with memo: the import of
  the start render, its pointer to memo, memo's config in the FHS env with the core's
  and the app's stores and the launcher glob right after the embedded ones, both stores in the closure and neither
  injecting, the launcher's store bound at `/etc/agent-sandbox/launcher.memo` with its binds and what it injects), its permissions broker (the
  read-only `/run/permissions` bind, the config with its folders, host sockets, standing grants (a folder and a grant that are off left out), `netnsNetkit` and the window's overview (features: `notifications` and `open-uri` only; binds, devices, D-Bus rules, the network, the implicit lines), the launcher config's; no
  `/run/dbus` or D-Bus capabilities for either launcher), and its `.desktop` file (name, Exec, the
  Permissions action, no `claude://` handler; both launchers' actions running the launcher by name, no store path). For both launchers, their app
  ID in the launcher config and `/.flatpak-info`, which names their only `.desktop`
  file, its `StartupWMClass` and the `desktopName` their asar gets; the
  default launcher's `.desktop` file keeps the `claude://` handler, adds `agent://`'s, and keeps
  upstream's actions, and lacks the Permissions action; the wrapper's prelude turning `agent://new?q=` into
  `claude://code/new?q=` and leaving the rest. For `work`, the
  Permissions window's `--app-id` in its broker's config.
- `stand-in`: the stand-in app built next to Claude Desktop, both with memo, from the stub app in another shape (its
  program `standin`, two `.desktop` files without `Actions=`): its launchers' packages hold their wrapper alone and a
  `.desktop` file the core wrote (Name, Exec, Icon, StartupWMClass, its action and Shell), the default one the icons;
  its `wrapperPrelude` in the wrapper ahead of the launcher;
  its environment doc imported, the core's part filled in for it, its own section that loads by topic left to memo and
  pointed to, no Claude Desktop in it; memo's stores with each section once, the core's naming no app.
- `paseo`: Paseo built for alice next to Claude Desktop, with the broker and a launcher `work`: the app root's
  `package.json` (the package's version, each launcher's `desktopName`), its `index.js` in node against a fake Electron
  (`paseo-app-root.js`: the ready line once, for a window visible once loaded or when shown; `setDesktopName` a no-op;
  a second instance's command line without the app root, a path and a link kept; new-agent links out of what main.js
  gets, asked only once a window is up, a Start for each provider ready and enabled, the one picked running a fake CLI
  from the home with it (its JSON after main.js's log lines, as Paseo's has it) and opening the agent, Cancel nothing, an empty or too long prompt, no provider ready and a
  failing CLI an error (without Chromium's log lines), a link after `--` or of another path left alone), the FHS
  env's init running
  `paseo-electron <app root> --no-sandbox`, the wrapper's prelude (a relative directory made absolute, the rest as it
  came), the doc bound at `/etc/claude/environment.md` and imported by `/etc/claude-code/CLAUDE.md`, Codex's system
  config bound at `/etc/codex/config.toml` (its servers with Codex's keys, the doc whole), both launchers' wrappers and
  `.desktop` files (`paseo://`, `agent://` and the icons on the default one alone), the state script's paths and nothing of
  Codex's in it, `config-defaults.json` against the literal of `DEFAULT_PERSISTED_CONFIG` in the input's source,
  `paseo-home.sh` (the home step, as built for alice with her home in the build's directory: Paseo's defaults with the
  initial settings over them and dictation off on a fresh home, the user's values winning the initial settings in a
  file that exists and those it lacks filled in, a list kept whole, the files private, the record, a second run changing nothing, the user's settings
  and servers kept, a server of the last launch removed, a user's server by a module server's name winning and
  unrecorded, truncated files left as they were with warnings; the plugins and `pluginsEnabled` on a fresh home, one
  off as it lands, the user's switches, `pluginsEnabled` false and own plugin kept, a plugin of the last launch
  removed, one at an earlier build's path moved with its switch kept, a user's plugin by a module plugin's ID winning
  and unrecorded), and no agent CLI in the doc's PATH section.
- `state-merge`: the state script's home step run unconfined for alice with her home in the build's directory: a
  truncated config of Claude Desktop's left as it was with the warning, the step going on, a valid one merged.
- `timer-calendar`: the sandbox's user units building with a calendar spec of the user's in the GC timer, and
  refusing `weakly` with the timer and spec named (`systemd-analyze calendar`, `fhs.nix`).
- `netns-netkit`: the package build compiles `netkit.bpf.c` with `-Werror` and runs its Go tests: `addr_test.go`, the addresses against Python over the same inputs, past taken ones (host routes among them), wrapping, never the first
  or last of the block, a full block refused, and the names of primaries; `main_test.go`, sandbox names (none, empty or past 47
  characters) and ports refused, every command but `uplinks` refused without a name, the sandbox dirs and primaries of a uid counted, the lock of a uid exclusive, and neither the lock of another
  uid nor one on `/run/sandbox-uplink` itself holding it up. `internal/caller`'s tests run with the launcher's
  (`netns_test.go`: `OpenNetns` against a child in its own user and network namespace, and the user namespace chain: a
  netns two user namespaces down accepted, refused as seen from a sibling user namespace and for one the user
  namespace of the caller owns).
- `sandbox-hooks`: the package build runs its Go tests: `config_test.go` (the owner check: links followed, another
  owner and a directory refused; the config: none without the file, the phases with their hooks and capabilities,
  a relative, missing or unowned hook, an unknown capability, phase or field refused), `run_test.go` (a hook's
  arguments, fd 3, empty environment, `/`, stdin, stdout on stderr, every hook run, a failure and the timeout as
  `errHooks` with their reports on stdout (name, why, output) and the output whole on stderr, a hook leaving a process
  that holds its output neither held up nor failed, a capability the process lacks refused and reported; `run` refusing a caller outside `users`, a bad name or pid and
  the caller's own netns before any hook runs, and running only the phase's hooks).
- `subid-broker`: the package build runs its Go tests (`main_test.go`):
  `parseMap`, and `authorize` against a client in a userns of its own and a
  target below it, refusing a client outside one, a sibling userns, the
  client's own and another uid, and `dieWith` ending the broker when the
  parent it was given is gone already.
- `dbus-proxy`: the package build runs the Go tests of it and its
  `internal/` packages with `-race`. Package main's go end to end, against a `dbus-daemon` of the test's that allows unrequested
  replies and eavesdropping (each test's control shows the proxy refusing
  what the bus would pass): a hidden name (not listed, no owner, a call unknown),
  `see` (visible, a call denied), `talk` (any call and its reply, by the
  owner's unique name too), `own`, call rules (method and path, an interface on a `/*`
  subtree, `@/*`, `*`), broadcast rules (none without a rule, with `see` or with a
  call rule alone, only the ones a broadcast rule matches, all with `talk` or `own`), versions (answered by the proxy,
  another interface's passed on by a call rule, another path's refused), replies (let through to calls let through, refused unasked both ways, a call
  carrying a pending reply serial refused), NameOwnerChanged by policy,
  `BecomeMonitor` and eavesdropping match rules refused, file descriptors
  both ways, `--fd` (the byte, exit and the socket removed when it closes, as
  nixpak starts it, with a config file), bad arguments refused (xdg-dbus-proxy's rule flags, `--config`
  missing, unreadable or invalid, `--filter` missing), libdbus's `dbus-send` as a
  client, sd-bus's pipelined SASL, an oversized message; through a client
  speaking the wire itself (`raw_test.go`, `guards_test.go`): a serial reused while pending and
  a second Hello, serials 0 and past the client's range, file descriptors
  either way for a client that cancelled their negotiation, bus calls without
  an interface, with a non-string match rule or on another interface, a call
  without a destination, a caller made visible, another uid, file descriptors
  during SASL, the hold after Hello until the rules' names' owners are known,
  both pending-reply caps; the limits
  (`limits_test.go`): `maxClients` connections and no more, a client over the memory budget disconnected while another goes
  on, queued file descriptors past a client's share, and accepting again after
  running out of file descriptors (the test binary as the proxy, with a low
  `RLIMIT_NOFILE`); and bus addresses. A stateful
  property test (`machine*_test.go`, `pgregory.net/rapid`) runs random sequences of `models/proxy.als`'s actions
  against the proxy with a config generated for each sequence from the world's names, paths, interfaces and members
  (`internal/gen`, valid by `spec.ParseConfig`, loaded from a file as `main` loads it), between a `dbus-daemon` of its own (with an activatable
  name whose start stays pending until someone takes the name: the test binary as `DBUS_PROXY_LAZY`), two services
  straight on the bus and up to three clients speaking the wire: clients connecting, saying Hello (twice) and hanging
  up, calls to names allowed and hidden and to unique names with fresh, reused and forged serials (and a call
  carrying a reply serial), calls to the bus (owners, names listed, owned, released and started, match rules with and
  without eavesdropping, `BecomeMonitor`), replies to calls asked and not; services taking and releasing names,
  calling clients, replying, forging replies to clients' pending calls (a pending start included) and broadcasting.
  Each step runs to quiescence (barriers through each connection, the bus dropping a connection that closed), then
  what arrived at each end, the connections closed and every name's owner match a reference model
  (`machine_model_test.go`, `machine_bus_test.go`: each client's name table, pending calls both ways, the bus's
  owners, match rules and pending calls; D1, D2 and D4). Its `Generated` action (`machine_gen_test.go`) sends
  messages from `internal/gen`, to the world's names and the grammar's and to the bus driver with any method, and
  `Properties.Get` of versions and near them, broken at the header or the bytes; `spec.ProxyReads` and `spec.ProxyVerdict` predict whether the proxy reads it and
  passes, refuses (which error), drops it or ends the connection, never consulting the proxy's parsers (one the proxy
  would pass with a body that contradicts its signature isn't sent: the bus's reaction is the bus's). `go test` runs 50 sequences of about 30 steps (a few seconds); more with `-rapid.checks=1000
  -rapid.steps=100` (or `RAPID_CHECKS`, `RAPID_STEPS`), a failure again with the `-rapid.seed` it prints.
  The `internal/` packages' tests, each alone: `wire` (a fuzz test of the header parser against godbus's decoder,
  run longer with `go test -run '^$' -fuzz FuzzParseHeader -fuzztime 30s`; a property test of the reader against
  `spec` on generated and mutated messages, `TestParseAgainstSpec`; the header's duplicate, wrong-type, unknown-field,
  IsValid and padding checks, the encode and decode caps; serial 0, file descriptors per message,
  pending and claimed, bodies left undecoded, the budget, and what readers and senders hold of it), `sasl` (`Serve`
  on a socket pair: EXTERNAL accepted with and without an initial response, file descriptors as negotiated,
  refusals, the command and line caps; `TestSASLAgainstSpec`, generated input against `spec.SASLServer`), `rules` (rules parsed as xdg-dbus-proxy's, the lookup, configs refused by
  example, and `TestConfigAgainstSpec`: 3000 generated configs, valid and near misses, taken exactly when
  `spec.ParseConfig` takes them, a field null beside one that gives the entry something among the misses, then each name's policy, calls, broadcasts and versions the model's), `judge` (state alone: a peer's reply to a call to the bus dropped, a unique name that left
  forgotten, a reply only to its caller, a version answered through a Ping and other properties, interfaces and paths
  judged by the rules; `TestVersionAgainstSpec`, `Properties.Get` calls near the versions of configs that always give
  some, against `spec.ProxyVerdict` and down to the version answered, since the machine's configs seldom do; the eavesdrop match, the bounded name and owned-name tables; the bus
  driver's default refusal, the monitoring guard on its own, Introspectable passing, the 4 KiB inspection cap; and a
  stateful property test, `machine_test.go`, that drives one connection's judge with the bus as a queue answered in
  order, with a config generated for each sequence, checking D1 and D2 after every step by `spec`'s model of it, with generated messages (`machine_gen_test.go`: grammar names and
  bodies, any bus driver method, `Properties.Get` of the config's versions and near them, mutations) judged against `spec.ProxyVerdict` down to the refusal's error name, 1000
  sequences in about a second; more with `-rapid.checks=20000 -rapid.steps=100`), `spec` (the specification's own
  examples) and `gen` (what it means valid is, by `spec`, configs too).
- `permissions-broker`: the package build runs its Go tests (`*_test.go`):
  durations (one past what a duration holds refused), parameter validation, consent (denied, allowed, a live grant
  covering the same request only, by value: keys in any order, -0 for 0), the requests the state machines once
  sampled as examples, each refused with its category or served (`refusal_test.go`), host commands (the schema subset's
  keywords, numbers against bounds and enums exactly, numbers past what a float64 holds (rounding to 0 too) or written
  in more than 800 digits or an exponent past ±400 refused, numbers written one way in parameters, a long enum said as a count, declarations refused for an undescribed or reserved argument, a
  bad name, result, timeout or glob, no consent title or a command without its phrase, or one blank, past 80
  characters or with a control character; the config's `consent` loaded; instances from a glob; the scope's parts
  in `state`, unrestricted first; the consent's lines in `state`, a phrase each with the commands sharing it, unrestricted
  first, marked by the schemas whatever the phrase says, and the summary's bounding values (alone, by name when
  several, opaque by digest); a call checked
  before the user is asked and told the scope, the window getting the call asking with its arguments whole
  (opaque ones by digest); the notification's summary ("Claude wants to" the title and the lease, the values left to the body) and its
  body's first line (the bounding values and the lease again, then the phrases), markup escaped, leases in hours and
  minutes, word for word for a declaration shaped like nixos-windows-vm's windows-vm, a bounding value as long
  as a parameter may be whole in the body with the lease, and one with U+2028, U+202E and U+200B escaped in the
  summary, the body and the pending request's `bounds` (`consent_text_test.go`); phrases counted in characters (Danish
  and CJK at the cap); a granted request's reason on the grant; a once grant covering only
  its call and refused to a request; a failing call's exit and stderr,
  recorded with opaque arguments by digest and its capability; image and text results, too much
  output stopping the unit; the unit's properties (the launcher's slice too) and a revoke stopping it;
  the validity; a grant ending with its instance; the MCP tools listed from
  the declarations and a call through them, also before the daemon
  listens), a request or window answer naming no instance
  refused without asking (and with a failing glob; not for folders), and an Allow refused when the instance went away
  while the user was asked, the refusal limit, a window answer with its
  narrowed parameters, standing grants (a config error refused: no such
  capability, folders, parameters it doesn't take, one twice; granted at start
  when their instance is there, once however many ask at once; a host command's
  calls without asking, told `maxValidity`; revoked or released, asked for until the
  daemon starts again), duration, lock (granted right after the watch is set up, which
  happens before the daemon serves; none granted when the lock stops being
  watched while the user is asked, nor when the screen locks while the grant is made live) leases, call units in systemd (faked), exclusive instances across
  launchers (locked by the instance, whatever other parameters
  a request carries; a sandbox's cleanup removing its own locks and leaving one without content alone; a sandbox's call units' pattern reaching no other's, `claude-desktop` none of `claude-desktop-work`'s), `share` through nsenter into a child's user and mount namespace
  (refused from another mount namespace, a second time, and once a process of
  the sandbox is in a copy of its mount namespace), `control.sock` refusing a peer in
  another user namespace, a peer gone after its `/proc` entries were read
  refused by `control.sock`, `share` and `request` (S13), the sandbox's
  namespaces pinned (helpers refused once its pid moves to namespaces of its
  own) and not found from a stale instance directory or in a user namespace
  that isn't a child of ours, the sockets end to end with `watch` events, the config's overview passed on in `state` (with the optional binds and devices a stand-in sandbox's mount
  table lacks as `absent`, binds that aren't optional never), and what
  the sandbox can't do to it: hold every connection (control.sock still
  answers, idle clients time out), send an oversized request, dress up a
  parameter or reason in the notification, make a click on its replacement of
  the broker's notification or an `ActionInvoked` of its own allow or
  `default` (a fake notification server on a `dbus-daemon` of the test's),
  or get a body click answered within a second, get `share` served twice, get a call's output after
  its lease ran out or for a grant revoked while it waited for a
  call slot; plus a window answer while the notification is up, pending requests
  in arrival order, a click on the notification's body (the `default`
  action, first: a deny, on cosmic-notifications the window's options and a
  deny without a window), an early click asked again in the same notification saying it came too soon, the clicks
  after it counted from when that notification first appeared (Allow clicked every 100 ms on one that keeps coming
  back answers), and a new notification with its own second where the server closes it on the action anyway
  (`early_test.go`), and unit
  names per launcher. Asking (`asking_test.go`): requests of one capability on other parameters each asked and each
  answered by its own answer, the same parameters again refused as `asking`, and `maxAsking` open per capability; a
  caller hanging up on `request.sock` taking its notification down (`ErrGone`) and its request out of the window,
  counting no refusal, the same request asked again at once, and a tool call the MCP client cancels doing the same
  (`mcp_test.go`), while whitespace after the request, such as the newline the decoder left unread, is no hang-up
  and more than whitespace is (`sockets_test.go`); no answer in time and a notification closed unanswered refused as
  `unanswered`, a body click or a foreign key as `denied`; and the journal: `Asking`, `Answered` (`via` the button, the body), `Timed out` and
  `Refused` with its category by the request's id, an opaque value by digest alone and the reason never. Ports (`ports_test.go`, against a fake `netns-netkit`): a grant running `grant` and `addr` with
  the sandbox's name and carrying the addresses, its release, lease, revoke and the end of the daemon running
  `revoke`, `grant` or `addr` of the helper failing leaving no grant and no port, a port, protocol or other key refused
  before asking, an answer from the window for another port refused, a standing port at start and `revoke --all` in the
  cleanup, with the sandbox found or not, and tried again while it fails until the sandbox ends, a grant of a port while the end of another revokes it (the revoke first, the
  port on), no capability without the helper and a request refused as without a network
  (not without the sandbox); and a stateful property test (`ports_machine_test.go`) of requests answered, releases,
  revokes, time passing, the helper failing to grant, to print the addresses, to revoke or to revoke all and
  recovering, and a crash with its cleanup (trying again, the ports on, while the helper fails to revoke all): after
  every step the live grants have their ports on and a port on without one is closing in the model and the broker,
  and once the helper revokes again time passing closes every closing port (P18). The folders' ceiling (`internal/mounts/ceiling_test.go`):
  a `*` for part of one name and never a hidden one unless the source's name starts with a dot, the longest match
  deciding, then a source without a `*`, then a read-only one, and the config's paths refused past one `*`, with `?`,
  `[` or unclean. Attach grants against a stand-in
  sandbox (a child in a user and mount namespace of its own with the grant
  directory bound in and shared): the source ceiling, the cloned tree
  received close-on-exec, a folder mounted read-only where the app sees it and
  not on the host, its holders listed and
  ended (one ignoring SIGTERM too; one holding it on a thread alone, by that thread's cwd, fd, root,
  mount namespace or an `open_tree` clone in no mount table; a clone of a file of it as a possible
  holder; a shared mapping with its fd closed, a possible holder once the file is deleted; a re-bind
  and a mapping that mountinfo and maps list after a line past a megabyte, and a mount of the grant's filesystem on
  such a line as a possible holder (`holders_long_test.go`); the scan's ten seconds holding inside one process
  and one mountinfo file (`internal/mounts/scan_test.go`); no holder for what the sandbox reaches anyway
  (`holders_reach_test.go`: the mounts of another live grant of the same folder or one beneath it, a bind the
  stand-in started with, a mount of another filesystem that got the grant's freed peer group, while a read-write
  re-bind beside a live read-only grant still counts, and no folder attached while holders are listed); not a process
  outside the sandbox; a re-entry's too, found by user
  namespace; on a release from inside too, and not a process by a stale
  record), detached before the holders' scan starts, with its mountpoint
  gone on revoke, a daemon started again
  taking over the shared grant directory and mounting a folder there, and
  the sandbox's attacks: a link out of the ceiling, a ceiling root swapped for
  a link, a link to a denied directory, a denied directory under another name
  (found by identity, as the source or beneath it), and a re-bind in a nested
  mount namespace (reported as a holder), a rename of the grant directory in M1
  hiding no holder, and the swap of a directory that is a
  mountpoint in the stand-in's mount namespace from a nested one (pivot_root,
  the old root detached, then a rename): the store directory holding the
  helpers' binary (they still run the daemon's) and the grant directory for a
  link to another mount (not unmounted by a revoke). Host sockets: declarations refused (a D-Bus bus, by
  path or by the bus address variables, `$XDG_RUNTIME_DIR`, a path holding it or a glob over it, the launchers'
  control sockets, nixpak's proxies, `.flatpak` and the lock directory, a relative path or an unset variable,
  neither or both of a path and an instances glob, another bounding argument, a bad name, no description, a
  name twice) and a glob match among the refused no instance; `grantedBy` (`hostsockets_granted_test.go`): a declaration naming no host commands, another socket, or commands bounded otherwise refused, a connection spliced under the commands' grant for its instance alone and closed by its revoke, a request of the socket asking for the commands and answered with their grant and the socket's address, a standing grant of it refused, and `list` naming the commands; the address there before any grant, a connection
  without a grant closed at once, one under a grant spliced to the host (the grant at
  `/run/permissions/sockets/<capability>/<instance>` with the default `PT1H` lease), a revoke closing every
  connection; an instance's address appearing and going with it on the timer, its grant ending with it; 64
  connections per address and the next closed at once until one ends; an address and a host socket past 108
  bytes; what's refused beyond (the systemd user manager, the accessibility bus, `.dbus-proxy`, `dbus-*`, `/proc`
  aliases, `/var/run`, `/run/dbus`, paths that aren't clean, globs whose `*` could fall within those, anything
  without `$XDG_RUNTIME_DIR`); a glob match that is a link, lies through a linked directory or isn't a socket no
  instance; a declared socket swapped for a link after the grant, also between the check and the connect, a
  `/proc/self/root` alias and a file not connected to; an instance name past 80 characters no instance and refused
  for its length, one of 80 reachable through a long grant directory, one of 60 é (120 bytes) no instance; a sync that looked before a grant's not
  closing its listener; a revoke during the connect closing the host's end whole; a grant without an address
  refused; no address made through a link; a stale address taken over; the addresses closed when the daemon
  ends. The MCP server: the nudge after 15
  minutes, not again right after, and in tool results; and the cleanup a stopped daemon's `ExecStopPost`
  runs (call units stopped, locks removed, folder grants detached, mountpoints and host socket addresses
  removed, also without the sandbox). Stateful property tests
  (`machine*_test.go`, `pgregory.net/rapid`) run random sequences of the
  protocol model's actions against the broker on the stand-in sandbox, with
  a fake clock, a glob in the folders' ceiling, with standing grants of a host socket by instance, the exclusive host commands and another host
  command in its config: requests of each type and host command calls
  from an anonymous caller, and floods of them, with their inputs generated from the declarations' grammar
  (`machine_gen*_test.go`, `machine_decls_test.go`: capability and command names and near-misses of them,
  parameters and a command's arguments using every keyword of the schema subset, with values at and past each
  limit, of other types, keys missing or extra, unicode (line and paragraph separators, bidi and other format
  characters too, which the question asked must show escaped), control characters, odd number and string encodings (numbers
  at and past the edges of a float64 and of their digits and exponent) and
  objects that aren't, leases, reasons, instance names and folder paths; `TestGeneratorShares` keeps each kind's
  valid share between a fifth and nine tenths), each judged by an oracle written from `docs/permissions.md`
  (`machine_oracle_test.go`, `machine_judge_test.go`) without the broker's own checks: refused with a category
  (`refused` in the answer, `refusal.go`) of a rule it breaks and nothing else changed, or served by a live grant,
  granted as a standing grant or asked (several requests of one capability open at once on other parameters, each
  gate by capability and parameters, `asking` past `maxAsking`); answers on the
  notification and in the window (leases and narrowed parameters generated too), no answer in time refused as
  `unanswered`, releases of live, ended and made-up grant ids, lock events,
  time passing, revoke, a restart (granting the standing grants whose instance is there and the locks, ended ones
  too), `share`, the instances changing (an instance gone closing its console's connections), connections to the
  instances' consoles (echoed from the host under a live grant, closed at once otherwise, kept open and closed
  when their grant ends), another launcher's exclusive locks and control.sock from inside.
  After every step the broker's grants and gates, its
  mounts, locks, host socket addresses and open connections and the window's view (the standing grants, ended
  and live, included) match a reference model
  (P1-P4, P6, P7, P9-P14, P16, P17; `models/README.md` lists the model's actions they leave to other tests). `go test` runs 150
  sequences of about 30 steps (about 25 seconds); more with
  `-rapid.checks=1000 -rapid.steps=100` (or `RAPID_CHECKS`, `RAPID_STEPS`, about three minutes),
  a failure again with the `-rapid.seed` it prints. Each of these broken on its own fails the extended run, and
  mostly the default one: a length limit off by one, the control-character check, a type check, the multiline rule,
  the integer check, the lease parser taking zero, an enum check.
- `permissions-window`: the package build runs, offscreen in Plasma's
  style, its Go tests (`window_test.go`: the operations against a fake
  `control.sock`, and the Qt glue, checked in `TestMain` since Qt wants the
  main thread: loading without QML warnings, the state arriving, a click
  reaching the broker through the property map) and `tst_permissions.qml`
  through `qmltestrunner` against a mock broker: an answer narrowed in its
  fields (kept through a refresh that rebuilds the list), deny, revoke then end (the holders of ended grants from the state, a possible one marked),
  a standing grant shown as from the config, the tabs (the requests in front while there are some and when one
  arrives, the user's pick otherwise), a folder request's resolved folder from the summary, the overview of the configuration (the features that are on with description and note, and no section without any; binds, devices, D-Bus, the
  network, the standing grants live and ended, the implicit lines; an item a row each, its value selectable; an optional bind or a device present or missing by
  the broker's `absent`), a repeated action still a change, Allow and Deny off for a second after a pending row moved up or was
  replaced in place, a grant expanded and collapsed (kept through a refresh), the
  badges (lease, from config, free arguments with a warning for an unrestricted one), a host command
  grant's summary as a sentence, parameters, holders, reason, consent lines (the phrase, an unrestricted badge, the
  commands sharing it), Details collapsed until opened (a long enum listed) and calls, the calls of ended grants, a host
  command request headed "Claude wants to" and the consent's title, its bounding values a row each and never
  editable (escaped runes escaped, in Claude's reason too), its heading on the lease picked, its consent lines,
  Details (the scope) and the call asking, its arguments a row each, its lease still editable (once
  and Claude's proposal offered, no session lease) and Allow sending no parameters, the protocol and port of a port request
  never editable and the line and addresses of its grant, and the text read-only and selectable.
  Repeater delegates aren't QObject children, so the Go side can't find
  them; Qt Quick Test can. `splash/splash_test.go`: the splash loads without QML warnings through a start and a
  failure without logos, a warning twice with Continue enabled at once and sending `continue` each time, what failed
  in the box beneath it and gone after, the step back after, the button's Abort once it shows writing the command and turning to aborting, then Close after a failure closing the window, an `activate` line putting its token in the
  environment and telling the window, and a line sets what it names (a new step's progress unknown until it says).
- `launcher`: the package build runs the Go tests of `cmd/launcher` and `internal/` with fake tools (the state
  script, nix-store, nixpak's launcher and the splash as scripts) and a notify socket of the test's: supervise
  sending READY=1 on the app's ready line and passing its arguments and output on, what the state script went on
  without logged as a warning, a refusal (a missing bind source)
  left in the result file before READY=1 with nixpak's launcher never run, an app failing before it's up shown in the
  splash with its status and last output, no splash being no obstacle, the tail's size, an abort from the splash while
  the app starts (nixpak's launcher stopped with SIGTERM, the result, READY=1, at least a second shown), Ctrl-C while
  the unit starts stopping it (`abort_test.go`); a launch while the unit runs leaving its token and signalling
  supervise, or failing without a token, and an inactive unit started; the DNS selection (`resolvconf_test.go`: the shapes of
  resolved and NetworkManager, servers on the uplink kept, those of a VPN, by link or by the `vpn` of NetworkManager,
  dropped with their domains, loopback, link-local and host addresses, other ports and a global private server routed elsewhere
  dropped, a public one kept, duplicates once, the priority order of NetworkManager, split DNS out with its search
  domains (the global CoreDNS of k3s for `~k3s.internal`, a link that is no default route, an entry of NetworkManager
  with a routing domain) while `~.` alone leaves a scope whole, routing-only domains and ones that
  aren't LDH names (a newline, a space, an underscore, a label of 64, 254 characters) out, 63-character labels kept; the option
  winning, no source giving an empty file, none without a network, the option set or not, a write only on a change;
  `dns_test.go`, against a fake resolved on a `dbus-daemon` of the test's as the system bus: a failed read keeping the
  file, a change before `follow` subscribed read after it, the bus ending and coming back followed again, a server on a
  link that is no default route left out and one on a link `GetLink` doesn't know kept); SIGUSR1 handing the token to the splash of a
  failed start and of the app ended (`activate_test.go`); a relaunch (`relaunch_test.go`: the status once the app was
  up passed on without an error shown, the vars file and the marker left, the next run without the caller's arguments
  taking the marker; before it status 1 and nothing left; without a relaunch status an error like any other and no
  `RestartForceExitStatus=`, with one the unit's); the store sync deleting nix/
  without a record, copying only what the store lacks with its progress short of 1, leaving a recorded store alone,
  refusing a store dir that is a link and deleting nix/ for a swapped one; the id maps (`maps_test.go`: the subuid
  range around the user's own id, an identity map and its subuid lines with the own id at either end, inside and
  outside a range); `launcher bwrap` in mode parent against a fake bwrap (`bwrap_test.go`: the maps written once it
  reported its child, then unblocked, the subuid and subgid lines on fds 22 and 23, its arguments after the
  launcher's; a failing newuidmap killing bwrap before it's unblocked); `internal/sandbox`'s `AppPid` on a real pid
  namespace tree (the app one level below the init, not one further down, two at its level ambiguous); a warning
  holding `acknowledge` until the splash's Continue and clearing it after, and going on at once without a listener or a
  splash, and the warning socket bound for a sandbox name at the cap and at its own limit, 55, with the longest
  runtime dir, and not for one a byte longer (`warn_test.go`, the warning's detail in the splash's `host` and cleared
  with it); `sandbox-hooks start` called with the pid and name, and a warning for its exit 3, with its report from
  stdout as the detail, or a refusal, a network hook's report (its name, exit and output) as the detail with its output
  still in the journal, and one leaving a process behind neither held up nor failed (`hooks_test.go`);
  `internal/hookout` (the last 20 lines kept, a line cut by the 4 KiB limit left out, names without the store hash); `ip` and a network hook getting nothing of the helper's environment (`helper_test.go`);
  a descriptor the caller left open across exec reaching a child before `closeInherited`,
  which a re-entry runs, and none after (`enter_test.go`).
- `request-send`: the build runs the Go tests (`cmd/request-send/main_test.go`), each call run through `run` as the
  broker runs the binary, against an httptest TLS server behind an httptest TLS proxy that tunnels CONNECTs, both
  on httptest's certificate: a read and writes arriving as sent through one CONNECT to the origin, the answer as it
  came (an error status, a redirect not followed), and exit 1 for an answer over 8 MiB or not UTF-8, certificates
  from another CA, a CA file without certificates and no proxy listening. Refusals with exit 2 before the proxy hears
  of them: methods outside the scope's, a GET with a body, paths that aren't from / or printable ASCII, too long,
  with a fragment or leaving the origin, bodies too long or with control characters, missing, extra or mistyped
  arguments, origins not in the list, proxies that aren't `https://host[:port]`, bad flags.
- `request-send-module` (`nix/checks/request-send.nix`, its eval tests in `claude-desktop-eval` as
  `testRequestSend*`): both capabilities on the launchers that turn the feature on with their own origins, proxies and CAs,
  the origin as the bounding enum and in `run`, their consent title and phrases, the read command's GET only and the
  write one's GET and POST with a multiline body, origins that aren't https origins or none and proxies that aren't
  `https://host[:port]` failing to evaluate, the assertion without `permissions.broker.enable`, and `permissions-broker
  serve` loading the declaration while refusing a broken one. Not covered: a real authenticating proxy (kmsproxy).
- `sandbox-uplink`: the package build runs its Go tests (`uplinks_test.go`: the uplinks found in a fake
  `/sys/class/net`, physical type-1 devices only, named ones replacing the search, names the einat TOML can't take
  refused when named and skipped when found; the einat config word for word; `sandboxes_test.go`: the gateway, the
  default route of the lowest metric through an uplink, none through a VPN alone, a sandbox dir removed only while it
  still names the gone primary, a primary without pins deleted only past the grace) and those of `internal/uplink` (the ULA /48 against HMAC in Python, machine IDs
  refused).
- `vm-uplink` (`nix/checks/uplink.nix`, needs KVM, part of `vm`): a workstation with
  `sandbox-einat` and `sandbox-uplink` from the NixOS module and a LAN host as its gateway; the test script stands in for the helper with a
  netkit pair forwarding through the host stack and bpftool registering its addresses. Both units without root and
  with exactly their capabilities, the einat config (eth0 and eth1, the blocks, the port range), the order `pre`, einat,
  `post` on ingress and einat, `egress` on egress, the map writable by a non-root member of the group with CAP_BPF
  without capabilities and refused to another group with CAP_BPF, the `mdns` map 0660, the `uplinks` and `gateways`
  maps (0640, eth0 and eth1, per family the default route of the lowest metric, its gateway, the source of mDNS
  queries and the MAC; one of another value size, as an earlier sandbox-uplink pinned it, replaced; an uplink whose `egress` fails to attach
  left out until it attaches), a registration of a gone primary removed and an `mdns` entry of a device that isn't a primary,
  an mDNS response of the LAN copied to the primary in the `mdns` map, also one whose UDP header lies outside the
  linear part (sent in at the ingress of an uplink from a dummy device), over IPv4 and IPv6 on the gateway uplink
  of the family and not on the other uplink, and a query of the LAN not,
  sandbox UDP over IPv4 and IPv6 SNATed to the workstation address
  on ports 61000-63999 and HTTP, replies arriving with forwarding to the sandbox blocks dropped in nftables (and not
  without `post`), LAN packets from the sandbox addresses dropped ahead of the host stack (and not without `pre`), LAN
  packets to the sandbox addresses dropped with einat running and stopped, also with `pre`
  removed (`post` refusing what `pre` didn't mark) and arriving with neither, sandbox sources kept off the LAN with
  einat stopped (and leaving without `egress`), also as frames from AF_PACKET with a vnet header whose IP header
  isn't linear (a workstation-sourced one leaving), the order back after an einat restart and after a link flap (pre
  moved as its other instance, and
  replies failing while einat is ahead of `pre` with sandbox-uplink stopped), a hot-plugged NIC getting an einat
  config and the programs, and with stand-ins for Cilium at the tail of both hooks returning `TC_ACT_OK` and another
  program at the head, both attached before einat and sandbox-uplink start: `pre` first, `post` and `egress` after
  einat and ahead of Cilium, also after a link flap and an einat restart, sandbox traffic NATed with replies, and
  sandbox sources kept off the LAN with einat stopped. A second machine, `bridged`, has its uplink NIC in `br0`: the
  einat config and the programs on `br0`, and the sandbox leaving from the bridge address. A third, `late`, boots
  without a NIC: einat skips, a hot-plugged NIC (renamed `up0` by a `.link` file) restarts it with that uplink
  and the programs on it, and another add event of the same NIC leaves einat running. The workstation and `late` run
  on q35 (as nixpkgs runs its test VMs once OVMF requires SMM), their NICs hot-plugged into a PCIe root port, QEMU's
  errors failing the test.
- `scripts`: shellcheck on `scripts/` and the module's scripts.
- `host-execs` (`nix/checks/execsites`, run by hand with `go test ./nix/checks/execsites/`): S12 over the Go sources
  of every binary in `cmd/` and `internal/`, which no package's own build holds together (`models/README.md`, lead 5).
  Every function that names nsenter is listed with what it does: one keeping capabilities through nsenter's exec joins
  the user, net and uts namespaces alone, each by a pinned fd, so its binary resolves on the host's mounts; the
  re-entry joins the app's mount namespace under `--no-new-privs` and `--preserve-credentials`, with nothing that keeps
  capabilities; `setns` is called by `enterM1` alone, and its listed callers reach no exec through their package.
  `rules_test.go` runs the rules on sources that break each. It reads syntax: an exec behind an interface or in
  another package isn't seen. A new helper goes into its lists (`sites`, `joins`) with the class it must keep to.
- `vm-launch`, `vm-store`, `vm-work`, `vm-live`, `vm-loop`, `vm-switch`, `vm-paseo`: the NixOS VM test
  (`nix/checks/vm/`, needs KVM), in seven parts that Nix runs in parallel;
  `vm` builds them all. Each boots the same two machines (built once; `paseo` a workstation of its own) and
  runs the shared prelude in `vm/default.nix` (helpers, the boot), then its
  part's script, `vm/<part>.nix`: `launch` the default launcher and the
  network (and the launcher `offline`, without one), `store` its store dir swapped or without a record, `--shell`
  starting the app, a relaunch (the stub exiting with the relaunch status once up, `~/stub-relaunch`: the unit
  started again once, the app at its pid in a sandbox of its own, the marker taken and the vars file read, no error,
  the re-entry finding the app), the chroot store at `/nix-root` (the FHS env's glibc failing `--verify-path` in the default store and
  passing in it, a build with that glibc as input seeing its `etc/rpc` alone), and a launch without `nsdelegate` (cleared by a second cgroup2 mount, as Cilium's does: the
  sandbox journal's warning, the cgroup read-only, a cgroup2 mount of its own still writing its subtree and nothing above it, no `systemd --user` and no scopes, the warning's remount restoring the options), `work` the launcher `work` next to the default one (its start hook failing: started without `mesh-1000`, the other
  hook run, the failure and the warning with the hook's report, name, exit and output, in its host side journal) with
  its permissions broker and mDNS (work has `permissions.network.mdns` off; `vm/mdns-query.py` queries from port 5353 in each
  netns, with the QU bit set: the default sandbox resolving `printer.local` of avahi on the router, over IPv4 and IPv6,
  the router seeing the queries from the workstation address and port 5353 without QU (a one-shot query from another
  port too, one sent from AF_PACKET and one with a known answer) and nothing of a response, a probe, a query with
  an additional section (an OPT record with an Owner option), a GSO datagram of a query and a response
  (`UDP_SEGMENT`), a query with bytes past its IP length or a query of work, a query from the LAN not reaching the default sandbox, work hearing nothing over IPv4 or IPv6, only the
  default primary in the `mdns` map, of 100 queries sent at once 15 to 30 leaving), `live` the broker's state machine tests, `loop` the
  default launcher launched and stopped 20 times, none failing (100 in `legacyPackages.<system>.vm-loop-full`, which
  CI's `test-vm` builds and `nix flake check` only evaluates: about 4 minutes; it prints the count; nixpak's launcher without `nixpak-launcher-reaper.patch` fails
  some, see `nix/patches/`), `switch` switches to the workstation's specialisations while the app runs (the slice's
  CPU weight changed, its unit file gone) and back, the app's unit untouched, `paseo` alice's Paseo (below). A router VM runs
  dnsmasq for DNS and stands in for the internet: its DNS points
  api.anthropic.com and github.com at itself and `dual.test` at its internet addresses of both families, which listens
  on 443, and it holds an address of each family off the LAN,
  behind the default routes of the workstation (the IPv6 one ahead of the one QEMU advertises on eth0); the
  `nameservers` of work name it, and the workstation runs resolved with it as the server of eth1 (beside `127.0.0.1`)
  and a dummy `corp0` with a server and domain of a VPN, which the default launcher follows. On the
  workstation VM, alice launches the sandbox with a stub app
  (`nix/checks/stub-app.nix`, shaped like the real package so the asar patch
  and FHS overrides apply), and a fake portal (`nix/checks/fake-portal.py`)
  serves the color scheme on her session bus. The test covers the setcap
  wrapper, links the sandbox planted in its state (a store dir that's a link
  refused, links in its home replaced, alice's files neither read nor written,
  the keyfile swapped for a link while it runs, the store dir swapped for a
  directory of its own between launches refused, and with no record of the
  store dir, `nix/` deleted, a subuid's files included, and the closure synced into a fresh one, recorded), `/nix/store` not renameable
  inside directly, the launcher refusing a missing bind source that isn't optional,
  the store sync, the app's tray item (it owns
  `StatusNotifierItem-<pid>-1` through the proxy at the pid `app-pid.sh`
  set, with no capabilities left), D-Bus through the proxy (`notify-send` reaching the fake portal's
  notifications; `xdg-open` reaching its OpenURI from a caller whose `/.flatpak-info` names the app, also by bare name
  without PATH, as Electron runs it (`/usr/bin/xdg-open`); a
  method of the portal no rule lists refused, a name without rules hidden (no owner, not listed); a
  fake Plasma on the fake portal's process: the tray's
  registration reaches it, its notification server, clipboard and another kded
  object don't, by name or by unique name; the proxy process running `dbus-proxy` from its store path), the subid maps (alice's auto range in the sandbox's userns
  from the host's view, the FHS env's identity map, `/etc/subuid` and
  `/etc/subgid` inside, `unshare --map-auto` and a root-mapping map through
  the shims and the broker, the shim in `/usr/bin`, a file written inside
  owned by alice, no capabilities over the netns, the broker refusing a
  client on the host and ending with the app), the scratchpad bind (mode 0700) and
  `claude-desktop-scratchpad-prune`, the sandbox's `systemd --user` (running, in `user/` with the app at its pid in
  `app/`, its timers listed, its path unit running `claude-desktop-store-gc` on the marker; the script refused on the
  host), the journal namespaces (the proxy's refusals as warnings on the host side and readable inside, the start's
  steps from bwrap's helper and the proxy and supervise's `Started` durations there, supervise's
  pump in the sandbox's, `logger` and `systemd-cat` inside, the host side's not writable from inside, the
  sandbox's entries stamped `sandbox/app`), the GTK theme following the color scheme (at
  launch, live, and the launcher's supervise, which follows it, being the app's unit and ending it), DNS from resolved in the sandbox (only the
  router and `lan.test`, a name resolving inside, a change of the server of eth1 reaching the file within seconds in place,
  the same inode), the netkit pair (`lo`
  and `eth0`, its addresses from the blocks and default routes, the primary routed to with forwarding on, the pins and
  their modes, the registration, alice kept from the pins), the hooks (`vm/default.nix`: the wrapper with
  `cap_net_admin=ep` alone, mode 2511 root:sandbox-hooks; `meshUp`, a start hook with CAP_NET_ADMIN, moving a dummy
  `mesh-<uid>` in with exactly that in its inheritable, permitted, effective and ambient sets and `noCaps` with none,
  both with `sandbox-hooks` as all their gids though bash, no environment and `/`; the launcher's `meshAddr`
  addressing and routing it; the sandbox refused `ip link set mesh-1000 down`; alice refused the `environ`, `mem` and
  fd 3 of her own hook while it runs; `sandbox-hooks` refusing a netns of bob, a bad name, the caller's own netns,
  `nobody` outside `users`, and a config or hook of alice's, with no hook run; `stopHook` run without capabilities
  when the unit of the app ends), the sandbox reaching the router and the internet stand-in
  over IPv4 and IPv6 and none of the LAN address of the host, a dummy interface, a host bridge or a container behind
  it (nothing of it on the bridge), nor `127.0.0.1` of the host with `127.0.0.1` routed out of the sandbox and
  `route_localnet` on both sides, a spoofed source (IPv4, IPv6) going nowhere, no AF_PACKET socket on `eth0` and no
  `ip link set eth0 down` from the sandbox, with or without a nested user namespace (the socket bound by root of the
  host as the control), a VLAN device on `eth0` (made as root
  in the netns) getting nothing out, `169.254.169.254`, `fd00:ec2::254`, `fd20:ce::254`, `fd00:42::42`, `100.100.100.200` and `168.63.129.16` on the router (cloud metadata services)
  reached by the host and not the sandbox while the internet stand-in is, a full-tunnel VPN (a dummy device as
  wg-quick and NetworkManager set them up: a table of its own with the default of main suppressed, and the two halves
  of the address space) taking the traffic of the host while the sandbox leaves through the uplink and nothing of it
  reaches the VPN device, the subnets of eth0 (QEMU's user network, an einat uplink without the default route) reached by
  the host and not the sandbox, a burst to 1000 random addresses of the /64 of eth1 adding at most 100 neighbour
  entries with the host still reaching the router, the host without an IPv6 default route (eth0 down, the one of eth1
  deleted): the sandbox without `::/0` within seconds, its IPv4 default kept, IPv6 failing at once and `dual.test`
  connecting over IPv4 within 2 seconds, then the route back on the host and in the sandbox, port forwarding (a port
  not granted refused, granted to alice over IPv4 and IPv6 with its
  flows recorded and refused to bob and root, the same port refused to a container the host forwards for, bob refused
  a grant without a sandbox, a SYN of the sandbox on a flow of alice with its TCP flags past the linear part (AF_PACKET
  with a vnet header, as root in the netns) not reaching the host while a linear ACK does, a flow gone after a RST of the host and marked after its FIN, revoked with its flows gone;
  a UDP flow of a connected socket whose last packet the test sets 121 seconds back passing no reply, one left alone
  passing it, one set 114 seconds back passing a reply 4 seconds later and not the one 12 seconds later (replies
  renew nothing), one whose port the test deletes from `ports` passing none, a socket of bob bound to the port of a
  flow after the socket of alice closed getting none; and with `rp_filter` off a UDP datagram
  and a TCP SYN from a sandbox address out of the container bridge to listeners of alice getting no answer into the
  sandbox and recording no flow), and forwarding on the primary back after a toggle of `all.forwarding`, the launcher
  `work` running next to the default
  sandbox (its own namespaces and addresses, neither sandbox reaching a listener of the other nor the host an ungranted
  port, its own tray item at another
  pid, its re-entry found by app ID, its state dir and GC root, a
  `notify-send` from each launcher reaching the fake portal from its app ID,
  which names a `.desktop` file in alice's profile with that `StartupWMClass`, and its
  permissions broker: the daemon's unit and its start limit, `/run/permissions` read-only, shared
  in the outer mount namespace and a slave where the app runs, `share` refused
  from there, the standing grants from the config: the host command, a tool of
  the MCP server's from its start, called without asking, a port reached from the host, and the host socket: an echo
  server of alice's
  reached at `/run/permissions/sockets/echo` (the test binary's `live-connect` as the client), a held connection
  closed by the revoke, one without a grant closed at once; grants through the MCP
  server that the test answers on `control.sock`: a port refused to the host until granted, then reached at the
  IPv4 and IPv6 addresses of the grant, refused again once revoked with the standing one, the flows gone, a UDP port
  echoing datagrams of a connected socket of alice over both once granted and not once revoked, and not back after a crash of the daemon,
  whose `ExecStopPost=` logs revoking the ports to the journal of the unit; the host socket again, a folder
  mounted read-only, nodev and nosuid where the app runs and one with a mount
  beneath it refused; a SIGKILL of the daemon closing its connections and ending its
  folder grant, the standing grants alone back under new ids after its restart, the overview in its state, no
  system bus socket inside, the Permissions window
  staying up against it with the launcher's app ID as its `--app-id`, the state machine tests run live (below), the daemon ending with the
  sandbox; its cgroups: the app's unit delegated, nothing in its root or in `sandbox/`, nixpak's launcher in
  `supervisor/`, bwrap's child and the app in `sandbox/app/` with the launching unit's environment, the default
  launcher's in a unit and slice of its own, the broker and a host command call units in the
  slice, both re-entries in `app/`; inside, `/sys/fs/cgroup` the sandbox's subtree alone, writable, without a unit's
  name, the host's cgroup2 with `nsdelegate`, the caps (66 and 5) on the unit's cgroup; `systemd-run --scope` giving
  a job a scope of its own with its `memory.max` and `cpu.weight`, the work slice's `cpu.weight` 50, killing one past
  64M with the app running on, and a stop of its scope ending what it left running; the sandbox refused writing its root's `memory.max` and `cgroup.max.descendants`, a
  process in its root, unmounting the bind from a nested user namespace, a 64th cgroup and a fifth level, both still
  refused after it lifts `sandbox/`'s own caps from a nested cgroup namespace rooted at `app/` (which nsdelegate allows),
  and a cgroup2 mount of its own in a nested cgroup namespace rooted at `sandbox/app/`, without `supervisor/` or the unit's caps), its own `/etc/hosts`, the closure's GC root on the
  host and `/etc` bound from the store except passwd, group and machine-id,
  `nettest.sh` inside the sandbox against a host
  service on the LAN address, loopback and a dummy interface, a `files`
  script each under `/etc` and `~/.config` running what it references, the
  `claude://` re-entry (in the app's netns and pid ns), both re-entries
  past a process at the app's pid in a pid ns of the sandbox's own, `XDG_CURRENT_DESKTOP`
  with COSMIC ahead of GNOME (KDE as is), `AGENT_SANDBOX_NOTIFY` in the sandbox's runtime dir, `claude-desktop --shell` (in the app's namespaces, with no_new_privs as `claude://` has it,
  the terminal's `TERM` with the fallback when its `TERMINFO` is missing, and
  starting the app when it isn't running, in the app's unit; on a pty of `script`, TIOCSTI from the shell refused
  while `dev.tty.legacy_tiocsti` is off and taken with it on, the control: the terminal is the shell's controlling
  one, and only the kernel keeps it from typing into the caller's), the host's runtime dir out of the sandbox
  (`agent-sandbox/` and `.flatpak/` and the session bus there on the host, none of them inside; the dir 0700 and
  alice's, no `.vars`, `.error` or `.activate` left by a start that worked), no process in the sandbox with a
  capability in any set once the app runs (`app-run.sh` there in `app-pid.sh`'s place, the `systemd --user` too), the wrapper refusing system
  users (the capabilities of the wrapper, setgid `sandbox-uplink`), and
  `netns-netkit up` refusing a second user, bob, alice's namespaces, each of
  its checks on its own, and alice a netns of hers below a user namespace
  root made and mapped her uid into, a netns of bob refused while 15 sandbox dirs of his and a primary without pins are there, that primary deleted by
  sandbox-uplink past its grace, then taken and its
  pins and registration removed by sandbox-uplink
  once it is gone; the pins, primary and registration of the sandbox gone with the unit of the app (sandbox-uplink
  stopped, so `ExecStopPost=` of the unit did it); then the launcher `offline` with `permissions.network.enable` off: inside `lo`
  alone and up, no IPv4 route nor default route, the router and the internet stand-in unreachable, an empty resolv.conf;
  on the host no `sbx-*` primary, no pins and no `ExecStopPost=` of netns-netkit (one of `sandbox-hooks stop`), the
  start hooks run all the same, no DNS warning in its journal namespace; and with its `open-uri` and `notifications` features off (the default without a
  network): the proxy refuses the portal's OpenURI, both through `xdg-open` (which names the feature) and as a direct call, and its AddNotification; no URI or
  notification reaches the fake portal, whose Settings and `Properties.GetAll` still answer.
  bob's commands go through `runuser`,
  not `setpriv`, which keeps root's capabilities through the exec. Debug it
  with `nix run .#checks.x86_64-linux.vm-<part>.driverInteractive`.
  The broker's state machine tests also run live there (`TestLiveMachine`,
  `live*_test.go`, skipped elsewhere): the test binary, built with `go test
  -c`, drives the work launcher's daemon under systemd from the host as
  alice, with a copy of itself inside the sandbox (through the launcher's
  re-entry) as the caller on `request.sock` and the client of the echo socket.
  The daemon has standing grants of the test host command and the echo socket.
  The actions: requests and calls generated as above from the declarations the daemon lists (folders beneath
  `/srv/notes`, outside it and `/srv/mounted`; no lease shorter than an hour) and judged by the same oracle,
  floods, and `share` from inside, connections to the echo socket (kept open while their grant lives), the
  user's answers and revoke through `control.sock`, releases, `systemctl restart`
  (the standing grants back),
  and logind's Lock of a graphical session of alice's made for
  it. After every step the window's state, the open connections,
  the grant directory and the mounts in the outer mount namespace and where
  the app runs match the reference model. 15 sequences with seed 1 (about a
  minute); by hand, `LIVE_RAPID` replaces the flags, for example
  `LIVE_RAPID='-rapid.seed=0 -rapid.checks=100' LIVE_TIMEOUT=3600 nix run
  .#checks.x86_64-linux.vm-live.driverInteractive`, then `test_script()`.
  A failure shrinks slowly here (each attempt replays its sequence live):
  `-rapid.seed` of the failing sequence with `-rapid.checks=1` and a long
  `-rapid.shrinktime` gets further.
  `paseo` runs on a workstation of its own (`paseoNodes` in `vm/default.nix`, so the other parts' closures don't take
  Paseo's): alice has `agent-sandbox.paseo` beside her Claude Desktop, the broker on, `/srv/project` bound, and a
  launcher `work` without the broker, both on a stub of `packages.paseo-desktop` (`nix/checks/paseo-stub.nix`): its
  `paseo-electron` runs the module's own app root (`index.js`, `package.json`) in node against a fake Electron
  (`paseo-stub-electron.js`: the single-instance lock on a socket in the home, `second-instance` with the second's argv,
  windows that show; the log in `~/paseo-stub.log`), whose `main.js` (`paseo-stub-main.js`) logs what the app got, and
  with `--exec` runs a command in the sandbox through the re-entry. It covers the launch beside Claude Desktop's sandbox
  (the ready line once, in the sandbox's journal; the app root on the package's Electron with `--no-sandbox` alone, the
  launcher's app ID as desktop name, the package's version; its pid, no capabilities, its own netns, mount namespace,
  address, unit, slice and store, neither sandbox reaching a listener of the other), the state step (Paseo's defaults
  with dictation off, the `permissions` server in `~/.claude.json`, both 0600; the same on a second launch; the user's
  dictation, server and key kept on a third; a truncated `~/.claude.json` and the record left as they were with the
  warning in the host side's journal and the launch going on; a server of the user's named `permissions` winning the
  name and the record emptied, the module's back once the user's is gone), Codex's `/etc/codex/config.toml` (the
  servers with Codex's keys, the doc as `developer_instructions`) and no `~/.codex` in the home, inside the doc where
  Claude Code reads it (`/etc/claude-code/CLAUDE.md`), no `claude` or `codex` on PATH, the app's PATH and the one a
  `bash -i -l -c` gets (the module's, then `/usr/bin:/usr/sbin`), the `permissions` server answering `tools/list` as
  `~/.claude.json` names it, the re-entries (`paseo /srv/project`, `paseo .` in `/srv/project/sub` reaching the app
  as that absolute path, and a `paseo://` link, each handed to the first instance without the app root and without a
  ready line, `paseo --shell` in the app's namespaces), and the launcher `work` (its app ID, pid, namespaces,
  `/.flatpak-info`, `.desktop` file, unit and slice, no `paseo://` handler but the default launcher's, `agent://`'s on both apps' default launchers alone, no server for
  the agents and Codex's config with the doc alone).

CI runs on pushes to `main` and on pull requests, split by what changed
(`.github/workflows/test-*.yaml`, each with its own `paths:`): `test-go`
builds the Go packages with their tests and `host-execs`, `test-module` the eval tests, the
app's closure and shellcheck, `test-vm` the VM test's parts (`vm-uplink` in a job
of its own, the rest in one, two at a time, the loop at 100 launches), and `test-models`
runs `models/check`. A change to docs alone runs none.

Every new test gets the revert check: break the implementation, see the test
fail, restore it.

Heavy runs go one at a time, under a memory cap: on 2026-11-04 a `nix flake
check` at this machine's defaults (`max-jobs = 32`, `cores = 0`) beside a
mutation run of four parallel `go test` workers most likely took the 64 GiB
machine down. Measured since: the flake check with `--max-jobs 4 --cores 4`
peaks at about 21 GiB, a serial mutation run at 1.5 GiB, `models/check` at
1.1 GiB. `models/check` caps itself (each model alone, a 4 GiB JVM heap with
SAT4J inside it, an 8 GiB address space): a model that needs more has too big
a scope, so shrink it and say what that costs; in the Claude Desktop sandbox
it also runs in a scope with `MemoryMax=8G`. There, the rest goes in scopes as
above; elsewhere, `nix flake check -L --max-jobs 4 --cores 4`, and extended
rapid runs and mutation runs one at a time under `prlimit --as=12884901888`
(not with `-race`, whose shadow memory needs a large address space).

Beyond the checks:

- In a consumer: build its config with `--override-input agent-sandbox
  path:<this checkout>`.
- Inside a running sandbox, `scripts/nettest.sh HOST:PORT...` checks that
  the given host-only services and 169.254.169.254 (a cloud metadata
  service) are unreachable and the internet is reachable.
