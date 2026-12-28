# agent-sandbox

Sandboxes for AI agents on NixOS: an agent's desktop app under nixpak (bubblewrap), with its own network namespace
on a netkit pair isolated by eBPF, its own single-user Nix store, and an environment doc for the agent running inside.
The sandbox is a core that knows no app; an app is a descriptor and a few modules on it. The apps are Claude Desktop
and Paseo.

## Layout

- `nix/home/sandbox/`: the core, the Home Manager module every app builds on, `agent-sandbox.<app>` with
  `launchers.<name>` beside the default launcher. `default.nix` has the fields of an app descriptor;
  `lib.nix` the shared helpers (`sl`), the names and ids every sandbox derives from its
  name; `environment.memo` the memo store of the core.
- `nix/home/claude-desktop/`, `nix/home/paseo/`: the two apps, each a descriptor, its modules and its memo store.
- `nix/home/compat/`: the compatibility layer, the link at the old path of the environment doc,
  `/etc/claude/environment.md`. The descriptors list it and only checks name it, so removing the layer deletes the
  directory, those lines and those checks.
- `nix/nixos/`: the NixOS module, the host side: journald namespaces and setcap wrappers (`sandbox.nix`), the hooks
  run through `sandbox-hooks` (`hooks.nix`), einat and sandbox-uplink on the uplinks (`network.nix`).
- `cmd/launcher/`: the launcher (`launcher --help`): the entry of the user, the app unit (`supervise`), the bwrap
  wrapper that maps ids and sets up the network and the cgroups, the splash, DNS for the sandbox.
- `cmd/netns-netkit/`: the setcap helper that joins a sandbox to the host by a netkit pair, with its eBPF programs
  (`netkit.bpf.c`) and the port grants.
- `cmd/sandbox-uplink/`: the service that keeps the uplink programs (`uplink.bpf.c`) around einat.
- `cmd/sandbox-hooks/`: the setcap helper that runs the start and stop hooks of the NixOS module.
- `cmd/subid-broker/`: writes uid and gid maps for user namespaces inside the sandbox, and once per launch attaches the
  launcher's mount list (`internal/attach`) where the FHS env's bwrap holds its child (`sandbox-hold`).
- `cmd/dbus-proxy/`: the session-bus proxy in place of xdg-dbus-proxy. `internal/spec` and `internal/gen` serve its
  tests alone.
- `cmd/permissions-broker/`: the permissions broker and the MCP server inside the sandbox (`docs/permissions.md`).
  Package main holds one concern per file; a capability type and its kind share a file, and a test sits beside its
  file, except tests through a grant, which stay with the core.
- `cmd/request-send/`: the host command behind the `request-send` feature.
- `internal/`: what the binaries share: `caller` (what the setcap helpers check of their caller), `uplink` (the
  contract between netns-netkit and sandbox-uplink), `sandbox` (finding a running sandbox), `mounttree` (running a
  host helper that mounts into a sandbox, and cloning a tree for it), `nofollow` (the one link rule for what a mount takes
  or goes onto, at launch and for a grant), `denied` (the one rule on what no sandbox may reach, for the binds of a
  launch and the grants of the broker, as `sourceRefusal` in `core.nix`), `attach` (the launcher's mounts into the app's mount namespace,
  `models/launch-attach.als`), `journal`, `proc`, `hookout`.
- `nix/packages/`: a package per binary from one Go module, each built from a source filtered to what it uses, with
  its own `vendorHash`. `permissions-window` (the Permissions window and the splash, Go with miqt and QML) is a Go
  module of its own. Also `einat` and `paseo`.
- `nix/patches/`: patches to inputs, each with a header saying why.
- `nix/checks/`: the flake checks (Testing).
- `models/`: the Alloy models, and the namespaces and threat model of the sandbox (`models/README.md`).
- `docs/permissions.md`: the design of the permissions broker and the D-Bus proxy.
- `scripts/`: `nettest.sh`, a reachability check run inside the sandbox; `ns-inject-spike.py`, the spike behind
  What's verified in `docs/permissions.md`, outside the checks.

Flake outputs: `homeModules.claude-desktop`, `homeModules.paseo`, `nixosModules.agent-sandbox`, a package per binary
and `einat` and `paseo-desktop`, `checks`, `tests` (nix-unit), and `legacyPackages.<system>.vm-loop-full` for CI.
The modules carry a `key`, so a consumer may import them twice.

## Rules

- Module defaults only hold what the module can't work without (the app's
  paths, the `/etc` entries, the Nix store).
- The core (`nix/home/sandbox/`, `nix/nixos/`, `cmd/`, `internal/`) knows no app: what is an app's goes in its
  descriptor and modules, never an `if` on the app in the core. A name that must differ between sandboxes is built from
  the sandbox's name, `<app>[-<launcher>]`; one in the sandbox's own store or `systemd --user` from the app's. Machine- and user-dependent
  settings, such as extra binds, go in the consumer's config.
- The sandbox always gets its own netns, with a netkit pair unless `permissions.network.enable` is off (`lo` alone, and what its hooks set up). There is no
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
- Maintenance runs (store GC) are the user's: the module
  ships the scripts, the user's hooks run them.
- Anything that widens the sandbox (binds, D-Bus rules, sockets, env,
  devices) needs the user's go.
- A launcher mount goes in the mount list (`internal/attach`), which follows no link at a source or destination
  (`internal/nofollow`, as the grants of the broker). A bind left to bwrap, which follows a link at a source, never has its source where the
  sandbox writes the directory that holds it: the module asserts it for the binds of `permissions.mounts` that bwrap
  mounts (`bwrapBinds` in `core.nix`), and for those the state script binds or the launcher writes at the source
  (`hostWritten`); a bind added elsewhere (nixpak's config, a feature module) needs the same look,
  as `/nix/store` beneath `/nix` got in `store.go`.
- No aliases for renamed options: the module is alpha, and its consumers move in the same change.
- An agent doesn't push. Commit locally; a human reviews and pushes.
- A Go file stays under about 400 lines, tests included, and holds one
  concern: longer files can't be audited.
- A comment says what the code can't: the reason for an odd choice, a security argument at the code that enforces it
  (one rule per line), a quirk with its version, a measured number. No history, nothing a doc says, no retelling of
  a name. A model tag (`P5`, `models/launch-host.als, L8window`) may stay; pointers to files and functions rot. A doc
  comment on an exported name adds to the name or goes.
- Each fact has one home: what a user or a host command author decides by in `README.md` or `docs/permissions.md`;
  the threat model and which test checks which property in `models/README.md`; why code is right in its comment;
  what a test checks in the test; what the agent inside needs in the memos, which may repeat the README; how to
  build, test and land a change in this file, which maps and points. A change rewrites the text it makes stale
  instead of adding a clause.
- Commit subjects: `<area>: <Capitalised summary>`
  (`claude-desktop: Add opt-in /dev/kvm bind`).

## Testing

`nix flake check` runs every check; CI runs them on a push. The checks are in `nix/checks/default.nix` and use a test
NixOS system with both modules, a user alice and a launcher `work` (the `home-manager` input exists only for it).
Each runs alone as `nix build .#checks.x86_64-linux.<name>`.

Before a commit, build only the checks a change reaches: a change to anything in the closure of the
sandbox rebuilds the VM images and runs every VM part, about twenty minutes on a 16-thread machine at Nix's default
jobs. Run the VM parts a change is about (`vm-paseo`
for the launch of Paseo, `vm-launch` for the network), and the whole run only for a change to how every sandbox starts
or is confined (the nixpak config of the core, the launcher, the helpers, the NixOS modules).

- `claude-desktop-eval`: the nix-unit tests of the flake output `tests`. Directly: `ulimit -s 61440; nix run
  --inputs-from . nixpkgs#nix-unit -- --flake .#tests.x86_64-linux` (nix-unit keeps the stack of the shell, and
  8 MiB overflows).
- `claude-desktop`, `stand-in`, `paseo`, `state-merge`, `timer-calendar`, `request-send-module`: builds of the
  module with checks on what it writes. `paseo` covers the `index.js` of Paseo.
- The Go packages: the build of each package runs its tests, `nix build .#<binary>`. `.#launcher` also runs the
  tests of `internal/`; `.#permissions-window` runs the splash and `qmltestrunner` on `tst_permissions.qml`,
  offscreen. `netns-netkit` compiles its eBPF with `-Werror`; `dbus-proxy` runs with `-race`.
- The rapid state machines take more runs with `-rapid.checks=1000 -rapid.steps=100` (or `RAPID_CHECKS` and
  `RAPID_STEPS`); a failure runs again with the `-rapid.seed` or `-rapid.failfile` rapid prints. `TestBrokerMachine`
  takes about 25 s by default and 3 minutes extended; `TestProxyMachine` a few seconds; `TestJudgeMachine` about a
  second, more with `-rapid.checks=20000` (it reads the flag alone). `go test -v` logs the generator shares of the
  broker. Fuzz the proxy header with `go test -run '^$' -fuzz FuzzParseHeader -fuzztime 30s` in
  `cmd/dbus-proxy/internal/wire`.
- `host-execs`: also `go test ./nix/checks/execsites/`.
- `scripts`: shellcheck on the shell scripts.
- `vm-uplink` and the VM parts `vm-launch`, `vm-store`, `vm-work`, `vm-live`, `vm-loop`, `vm-switch`, `vm-paseo`
  (`nix/checks/vm/`, `nix/checks/uplink.nix`) need KVM; `vm` builds them all. Debug one with
  `nix run .#checks.x86_64-linux.vm-<part>.driverInteractive`. `vm-loop` launches 20 times,
  `legacyPackages.<system>.vm-loop-full` 100 (about 4 minutes).
- `vm-live` runs the broker machine live (`TestLiveMachine`), 15 sequences with seed 1, about a minute. By hand,
  `LIVE_RAPID` replaces the rapid flags: `LIVE_RAPID='-rapid.seed=0 -rapid.checks=100' LIVE_TIMEOUT=3600 nix run
  .#checks.x86_64-linux.vm-live.driverInteractive`, then `test_script()`. A failure shrinks slowly, each attempt
  replayed live: its `-rapid.seed` with `-rapid.checks=1` and a long `-rapid.shrinktime` gets further.
- `models/check` runs the Alloy models (`models/README.md`).

Every new test gets the revert check: break the implementation, see the test fail, restore it.

CI runs on pushes to `main` and on pull requests, each workflow (`.github/workflows/test-*.yaml`) on the paths it
lists: `test-go` the Go package checks and `host-execs`, `test-module` the eval and module checks and shellcheck,
`test-vm` the VM parts two at a time with `vm-loop-full` and `vm-uplink` in a job of its own, `test-models`
`models/check`.

Heavy runs go one at a time, under a memory cap. Measured peaks: `nix flake check -L --max-jobs 4 --cores 4` about
21 GiB (at the Nix defaults, every job with every core, it can take the whole machine), a serial mutation run
1.5 GiB, the broker machine at `RAPID_CHECKS=1000 RAPID_STEPS=100` about 1 GiB, `models/check` 1.1 GiB.
`models/check` caps itself (each model alone, a 4 GiB JVM heap, an 8 GiB address space): a model that needs more has
too big a scope, so shrink it and say what that costs.

- Inside the Claude Desktop sandbox, heavy jobs run in a scope (`environment.memo`, `jobs-scope`), so going past the
  limit kills the job and leaves the app: `systemd-run --user --scope --unit=check -p MemoryMax=24G -p
  MemorySwapMax=0 -p CPUWeight=50 -p OOMPolicy=kill -- nix flake check -L --max-jobs 4 --cores 4`, then
  `systemctl --user stop check.scope`; extended property runs with `-p MemoryMax=4G`. `models/check` puts itself in
  a scope with `MemoryMax=8G`.
- Elsewhere: `nix flake check -L --max-jobs 4 --cores 4`, and extended rapid runs and mutation runs one at a time
  under `prlimit --as=12884901888`, without `-race`, whose shadow memory needs a large address space.

Beyond the checks:

- The Permissions window against a mock broker, for its looks: `nix run .#permissions-window.preview -- --help`.
- In a consumer: build its config with `--override-input agent-sandbox path:<this checkout>`.
- Inside a running sandbox, `scripts/nettest.sh HOST:PORT...` checks that the given host-only services and
  169.254.169.254 (a cloud metadata service) are unreachable and the internet is reachable.
