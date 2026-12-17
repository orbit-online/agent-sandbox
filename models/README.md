# Threat model of the sandbox

[Alloy 6](https://alloytools.org/) models of the Claude Desktop sandbox
and its permissions broker. This file is the inventory they start from:
who runs where, what crosses the sandbox's boundary and how each crossing
checks its peer, what the attacker can do, and the properties the models
check. Properties are numbered (S for structure, P for the broker's
protocol, L for the launch path, D for the D-Bus proxy, N for the network on netkit) so model files, Go tests and commit
messages can cite them.

Sources, as of main 491eb09 (the broker's protocol as of acbceda, the
network and the launch path as of 919484e):
`docs/permissions.md`, the namespace diagram at the top of
`nix/home/sandbox/default.nix` (the core, `nix/home/claude-desktop/` before the core was split from Claude Desktop's
app), the module's scripts, and the Go
in `cmd/`. Where the docs and the code disagree, the
inventory follows the code and says so.

## Running

```bash
models/check
```

Runs every model with a command and prints `ok`, `known` or `FAIL` per
command; works from any directory. A check holds when Alloy finds no
counterexample within its scope. A check with `expect 1` is a known
finding: it has a counterexample, and `check` prints `known`. A known
finding whose counterexample goes away is a `FAIL`, so its `expect 1`
can't go stale. The comment right above each command says which claim it
encodes, with its number from this file. Without `alloy6` and `jq` on
`PATH`, `check` re-runs itself in `nix shell nixpkgs#alloy6 nixpkgs#jq`.

```bash
models/check -v sandbox   # one model, every command's claim and instance
models/check --known      # the known findings and their claims
nix run nixpkgs#alloy6    # the GUI, to draw an instance
```

## Principals

Host side, trusted. All run as the host user (uid 1000 in the diagram)
in the init namespaces unless noted.

1. **Host user**: the terminal, the desktop, a host Claude Code session.
   Launches the sandbox and answers consent.
2. **permissions-broker daemon**: one per launcher, the transient user
   unit `<sandbox>-permissions.service` (`<sandbox>` the sandbox's name, `<app>[-<launcher>]`)
   (`Restart=on-failure` up to 3 starts in 10 minutes,
   `ExecStopPost=permissions-broker cleanup`). Listens on `request.sock`
   and `control.sock` and at the host sockets' addresses, runs host
   command calls, grants the config's standing grants at start. Its
   helpers (`make-shared`, `clone-tree`, `move-tree`, `detach`) run
   through `nsenter` in the user namespace that owns M1, with every
   capability there, exec'd on the host's mounts; all but `clone-tree`
   then join M1 on a thread of their own and resolve only the grant
   directory there.
3. **Permissions window**: Qt app, a client of `control.sock`. Answers
   pending requests, revokes, ends holders.
4. **Notification daemon** (Plasma's): draws the consent notification the
   broker posts over D-Bus (godbus) and signals the action. The sandbox
   talks to it too.
5. **dbus-proxy** (`cmd/dbus-proxy`): started by nixpak in place of
   xdg-dbus-proxy, in a plain bwrap, its rules from the JSON config of
   the module; filters the session bus
   for the sandbox, by call rules only (no `talk`, which reaches every
   object the name's owner exports): Settings on the portal;
   Notification on the portal with the `notifications` feature (the app's
   notifications go through it: libnotify with `NOTIFY_FORCE_PORTAL`, the
   app's own backend patched out); OpenURI on the portal with the
   `open-uri` feature (both features are on with the network unless the
   launcher sets them, D5); with the tray `RegisterStatusNotifierItem` and `Properties.Get` on
   `/StatusNotifierWatcher` and one StatusNotifierItem name to own. Not
   `org.freedesktop.Notifications`. A call to an owner's unique name
   is checked against the rules of every name it holds. Its rules are
   fixed at start.
6. **Launcher**: `cmd/launcher` (the user's entry, the app's unit with the
   store sync and the GTK theme, and bwrap for nixpak, mode subid, whose
   helper writes the maps, lays out the cgroups and sets up the network),
   nixpak's launcher. What they do in the sandbox's
   home and store runs confined (`confine.sh` and `state.sh`: a bwrap with
   only its closure and those directories). Re-entries (`claude://`,
   `--shell`) and `--permissions` go through it.
7. **subid-broker**: started by the launcher's bwrap as the transient
   unit `<sandbox>-subid.service` in the launcher's slice,
   `BindsTo=` the app's unit. Exits when bwrap does (a pidfd on it, opened
   before the socket exists, while the launcher still waits for it), or at
   once if bwrap is gone already. A launcher that gives up on its socket
   stops the unit before it exits, so the broker can't watch whatever
   takes the pid next (L8window in `launch-host.als`). Writes uid and gid maps for user
   namespaces in the sandbox, on `/run/subid-broker.sock`.
8. **netns-netkit**: setcap `cap_net_admin` and `cap_bpf` wrapper,
   setgid group `sandbox-uplink`, executable by everyone; the helper
   refuses callers outside group `users`. `up` creates the netkit pair
   (the primary `sbx-<uid>-<hash>` in the host netns, the peer `eth0` in
   the sandbox netns, both ends with policy blackhole), attaches and
   pins the programs `peer` and `primary` and registers the sandbox
   addresses (with `--mdns` its primary in the `mdns` map too); `down`
   unregisters and unpins; `grant` and `revoke` a port for forwarding;
   `addr` prints the sandbox addresses, `uplinks` the default-route
   uplinks of the `gateways` map (for the DNS of the launcher).
9. **Call units**: `perm-<sandbox>_call-<id>`, one transient user
   unit per host command call (`systemd-run --pipe`), `BindsTo=` the
   daemon's unit, `RuntimeMaxSec=` the command's timeout; runs the
   command the config declares with the call on stdin. The instances
   globs are read by the daemon itself.
10. **Host targets**: what host commands and host sockets reach (a VM, a
    host socket's server), reached only through a call unit or a
    connection the daemon splices.

Sandbox side, the attacker (see Attacker). Uid 1000 (kuid) unless noted.

11. **bwrap's init and the FHS env script**: in U1, N, M1, P, without
    capabilities. The script runs the launcher's bwrap in mode parent,
    which sends `share`.
12. Retired with the netkit network (2026-11-12): udhcpc, which parsed
    DHCP packets from the LAN in U1 with `net_admin` and `net_raw`. The
    bwrap helper now puts the addresses and routes on `eth0` itself
    (`ip -batch` through `nsenter`, before the app starts), and nothing
    of it stays in the sandbox namespaces.
13. **The app** (Claude Desktop): in U2, N, M2, P2 at pid `APP_PID`.
14. **Claude Code sessions** and what they spawn: shells, the local MCP
    servers, `permissions-broker mcp` (the `permissions` MCP server, a
    client of `request.sock`), anything Claude runs.
15. **Nested**: anything the above start in user, mount, pid or network
    namespaces of their own (`unshare -Urm`, bwrap, rootless containers),
    with maps from subid-broker.
16. **Re-entries**: `claude://` (`/init`) and `--shell`, both under
    `setpriv --no-new-privs` set on the host, joined into the app's
    namespaces by `nsenter` from the host. Inside once joined, but their
    parent is a host process.

Added with the journal (17) and the sandbox's systemd --user (18), and
with the netkit network (19, 20):

17. **journald@<sandbox> and @<sandbox>_sandbox**:
    two journald namespaces per launcher, host side, root
    (`systemd-journald@.service`). The host side's takes entries from the
    host helpers through systemd-cat (supervise, bwrap's helper and the D-Bus proxy in
    `supervisor/`, the broker's and subid-broker's units); the sandbox's
    from the sandbox and supervise's pump of nixpak's
    output (the app's stderr among it). Stamps the trusted fields (`_PID`, `_UID`, `_SYSTEMD_CGROUP`,
    `_COMM`, `_EXE`, ...) from the sender's credentials and from
    `/proc/<pid>` by pid (systemd 260.5 has no pidfd in journald).
18. **systemd --user manager**: in the sandbox, uid 1000 in U2, M2, P2
    like the app, in `sandbox/user/` next to `sandbox/app/`; no D-Bus
    (`DBUS_SESSION_BUS_ADDRESS` unset), clients on
    `$XDG_RUNTIME_DIR/systemd/private` (the sandbox's own `/run` tmpfs).
    Runs the store GC and scratchpad prune timers, the `.path` unit on
    `/nix/var/<app>/gc-pending` and `systemd-run --user --scope`
    jobs. Started by `app-run.sh` after the app's fork (L11). Its units
    come from the sandbox's home, so it is the attacker's. It adds no
    crossing beyond the journal's: everything it reaches (its socket, the
    delegated cgroup subtree, the store, the home) the sandbox reaches
    already. Not in U1, M1, P: there its forks would leave P2's pids alone,
    but jobs the app asks for would run in U1 with the owner's
    capabilities over U2, M2 and P2, which nothing the app starts holds
    today (B2).
19. **sandbox-uplink**: the system service `sandbox-uplink.service`,
    user and group `sandbox-uplink` with CAP_BPF and CAP_NET_ADMIN alone.
    Keeps `pre`, `post` and `egress` attached around einat on every
    uplink, pins the `uplinks` and `gateways` maps in its bpffs at
    `/run/sandbox-uplink`, joins the mDNS groups on the uplinks, turns
    forwarding on again on the primaries and removes the registrations and
    pins of sandboxes whose primary is gone. Its programs parse every
    packet of the uplinks; the service itself reads none.
20. **einat**: einat-ebpf, unmodified, as `sandbox-einat.service`
    (DynamicUser, CAP_BPF, CAP_NET_ADMIN and CAP_PERFMON); NAT44 and
    NAT66 of the sandbox blocks on the uplinks, its config written by
    `sandbox-uplink einat-config`. Its programs parse every packet on the
    uplinks, from the LAN and from the sandboxes.

## Namespaces

| ns | kind | owner userns | created by | who has capabilities over it |
|---|---|---|---|---|
| init | all | - | kernel | host root; the host user over nothing of the init namespaces |
| U1 | user | init, owner uid 1000 | nixpak's bwrap (`--unshare-user`, maps by subid) | every host process of uid 1000 (owner rule); bwrap's setup before it drops them; `ip` of the bwrap helper (`nsenter --keep-caps`, before the app starts); the broker's helpers after `nsenter --user` |
| N | net | U1 | nixpak's bwrap | as U1; netns-netkit creates `eth0` there from init with `cap_net_admin` |
| M1 | mnt | U1 | nixpak's bwrap | as U1 |
| P | pid | U1 | nixpak's bwrap | as U1; bwrap's init is pid 1 here, the broker's `sandbox.pid` |
| ipc, uts, cgroup | | U1 | nixpak's bwrap | as U1 |
| U2 | user | U1, owner uid 1000 | the FHS env's bwrap (identity map of U1's ids) | every process of uid 1000 in U1 or init (owner rule); app-pid.sh with CAP_CHECKPOINT_RESTORE until it execs into app-run.sh without it |
| M2 | mnt | U2 | the FHS env's bwrap; copy of M1, `/run/permissions` a slave of M1's | as U2 |
| P2 | pid | U2 | the FHS env's bwrap | as U2 |
| U3... | user | U2 or below, owner the creator's euid | the sandbox (`unshare`, bwrap, podman) | the sandbox, fully: it is their owner |

U1 maps inner 0-999 and 1001-65535 to the user's `/etc/subuid` range and
1000 to 1000; gids likewise with 100. U2 maps all of U1's ids as
themselves. The time namespace stays the host's (the re-entries skip it:
joining needs CAP_SYS_ADMIN in init).

## Crossings and peer checks

| crossing | listener / actor | reachable from | checks |
|---|---|---|---|
| `request.sock` (`/run/permissions`, ro bind of `$XDG_RUNTIME_DIR/agent-sandbox/<sandbox>-permissions`) | broker | M1, M2 and copies; the host | `SO_PEERPIDFD`, pid from fdinfo, peer alive after the read; 64 connections, 10 s, 1 MiB; `share` only from M1 (`sameNsAs` by pid); a call's arguments against the command's schema before asking |
| `control.sock` (`$XDG_RUNTIME_DIR/agent-sandbox/<sandbox>-permissions-control.sock`, 0600, not bound) | broker | host only, unless a bind or ceiling exposes it | `SO_PEERPIDFD`; same user namespace as the daemon, except `watch`, which both sockets serve before the op dispatch |
| host socket addresses (`/run/permissions/sockets/<capability>[/<instance>]`) | broker, from its start or the instance's appearance | M1, M2 and copies | none of the peer: a grant is the sandbox's. Spliced to the host socket only while a live grant of that capability (or of the host commands its `grantedBy` names) and instance covers it, closed at once otherwise and when the grant ends; bytes only, no fds; 64 connections per address |
| `/run/subid-broker.sock` | subid-broker | M1, M2 and copies | `SO_PEERCRED` uid and `SO_PEERPIDFD`; client's and target's `/proc` entries owned by that uid, checked against their pidfds; client not in the broker's userns; target's parent userns the client's or below; the kernel then checks the map against the parent |
| netns-netkit `up <pid>`, `down`, `addr`, `uplinks`, `grant`, `revoke` | netns-netkit | the host, callers in group `users` (setcap; under bwrap's no_new_privs file caps don't apply) | `/proc/<pid>` owned by the caller, by pidfd; netns not the caller's; its owner userns below the caller's, and the one right below the caller's on the way up owned by the caller's uid |
| `nixpak-bus` | dbus-proxy | M1, M2 | the proxy's fixed rules |
| the netkit pair (`eth0`) | the programs `peer` and `primary` on its host end | N, and what the sandbox routes through `eth0` | N1-N14 (`network.als`): sources other than the sandbox addresses dropped, out only through an einat uplink, local delivery only on a flow the host opened to a granted port |
| `/run/sandbox-uplink` (bpffs: the registration, `mdns`, `uplinks` and `gateways` maps, the pins of each sandbox) | sandbox-uplink (19) and netns-netkit | the host, group `sandbox-uplink` (the setgid of netns-netkit) alone; not bound | file modes on the pins (0660 the registration and `mdns`, 0640 `uplinks`, `gateways` and the `sandbox` map of each sandbox, 0600 the rest of the dir of a sandbox, owned by its user); netns-netkit acts only on the dirs of the caller uid |
| notifications | notification daemon; the broker talks to it over godbus | host and sandbox (through the proxy) | each button's action key is random per notification, so a look-alike's or a replaced notification's buttons aren't the broker's (a click there denies); `ActionInvoked` and `NotificationClosed` count only from the current owner of `org.freedesktop.Notifications`; an action within 1 s of the notification appearing is ignored and the question asked again. The sandbox posts look-alikes through the portal, which keys them by app ID: it can't replace or close the broker's |
| `bwrapinfo.json`, `info` under `$XDG_RUNTIME_DIR/.flatpak/` | read by broker and launcher | host only (not bound) | child-pid's mount ns differs from the reader's; pidfd taken, file re-read |
| grant directory entries | broker creates on the host | sandbox reads through the ro bind | `O_NOFOLLOW` dirfd, random names; daemon refuses a grant dir that isn't its own directory; in M1 the helpers open it with `RESOLVE_NO_SYMLINKS`, check it's the host's directory (device and inode) and a mount root, and act on single entries beneath it |
| attach mounts | broker's helpers | appear in M1, propagate to M2 and slaves | source ceiling and denied directories (lexical, then `openat2` without links or mount crossings beneath the root), no submounts, ro/nodev/nosuid |
| the daemon's config (ceilings, standing grants) | the Home Manager module, a read-only path in the host's Nix store | host only (the host's store isn't bound) | nothing writes it at runtime; what the user ends lives in the daemon's memory |
| helper binaries | nsenter, setpriv, ip, the launcher's scripts | resolved on the host's mounts | never in M1 or M2, where the sandbox can swap a directory (S12; `nix/checks/execsites` keeps later ones to it). By their store paths, and what runs with capabilities in a sandbox namespace (`ip`, the launcher's `network.hooks`) with an empty environment: the bwrap helper's own is the sandbox's, and its PATH may name a directory on the host that the sandbox writes (`extraPath` in a read-write bind) |
| a bind's source | nixpak's bwrap, at every launch, following a link there | the sandbox, where it writes the directory that holds the source: beneath a read-write bind's source, its home or its scratchpad | the module refuses such a bind (`core.nix`, `nestedBinds`), so no source lies where the sandbox can put a link; the store beneath `/nix` aside, which the launch checks itself (`store.go`). Not covered: a source beneath a folder the broker's ceiling lets the user grant read-write |
| a re-entry (`claude://`, `--shell`) | the launcher, the caller's child | U2, M2, P2 | carries the sandbox's environment the wrapper filtered, the caller's standard streams and, on a terminal, its session; no other descriptor (`closeInherited`). The terminal is the shell's controlling one, so TIOCSTI would type into it for the caller's shell: the kernel refuses it without CAP_SYS_ADMIN while `dev.tty.legacy_tiocsti` is off, as NixOS kernels have it (an assumption left to a VM test, `vm-launch`: "--shell on a terminal") |
| the app's pid (`app-pid.sh`) | FHS env's init with CAP_CHECKPOINT_RESTORE | P2 | dropped before the app's fork, by the script's own exec into `app-run.sh`, which forks the app and refuses to run with a capability; or before the app's exec when the pid can't be set |
| journal sockets: `socket`, `stdout`, `dev-log` of the launcher's sandbox journald namespace (`_sandbox`) at `/run/systemd/journal/{socket,stdout}` and `/dev/log` (0666, root's on the host) | journald@claude-desktop (17), root | M1, M2 and copies; supervise's pump too; the host side's namespace's sockets aren't bound | trusted fields only from the kernel's credentials and `/proc/<pid>`, read by pid when an entry is flushed (a stream's line when its newline or EOF comes), so a recycled pid lends a host process's cgroup (S15); fields with a leading `_`, a stream's unit id and `OBJECT_PID` refused from uid 1000; the namespace's own size cap and rate limits. New host attack surface: the first root daemon the sandbox feeds directly, with journald's parsers (native, syslog, stream, memfds) on input the sandbox chooses (systemd fuzzes them; journald@'s unit is sandboxed); a flood rotates only the sandbox's own namespace |
| journal storage: `/var/log/journal/<machine-id>.claude-desktop[-<name>]_sandbox` ro at `/var/log/journal/<machine-id>`, and the host side's `.claude-desktop[-<name>]` ro under its own name | journald writes | the sandbox reads both | none: the helpers' messages (the proxy's refusals, which is why it's bound), command lines, executables and host pids, which the pid namespace hides otherwise |
| the sandbox's home, store and the binds of `~/.claude` and `~/.config/Claude` | the launcher writes (config merge, `user-dirs.dirs`, `resolv.conf`, the GTK keyfile while it runs, the store sync) | the sandbox writes them, links included | `state.sh` in a bwrap holding only its closure and those directories; files replaced by rename; a store dir that's a link stops the launch |
| `/nix/store` where the sandbox runs | a mount of its own, the closure's ro binds on it | the sandbox writes beside the binds, and can rename it from a nested namespace | nothing host-side resolves a path there; a store dir other than the one the launch recorded (the launcher's `store.go`, by device and inode), or no record, and `nix/` is deleted and the closure synced into a fresh one |

## Trust boundaries

- B1: host processes | everything in U1 and below. Crossed by the sockets
  above, binds, D-Bus through the proxy, the netkit pair (N1-N14), and the host's own
  `nsenter`s (the bwrap helper, the broker's helpers, re-entries).
- B2: U1 | U2. U1 holds the capabilities over N, M1, P; nothing in U2 has
  any there. Crossed by the FHS env's start and the propagation of
  `/run/permissions`.
- B3: one launcher's sandbox | another's. Separate namespaces, netkit
  pair and addresses, state dir, broker; shared lock files for exclusive instances and the user's
  runtime dir on the host.
- B4: consent: what the user sees and clicks | what the sandbox can draw.
  The broker's notification and the window against look-alike
  notifications. The sandbox reaches notifications through the portal
  only, not the notification server or the rest of what its process
  exports (plasmashell's on-screen display, clipboard, scripting, quit).

## Attacker

Anything a process in the sandbox can do, with every principal of 11 and
13 to 16 (and 18, once built) under its control.
The models give the attacker these moves:

1. Run any code as uid 1000 in U1 (no capabilities), U2, or a namespace of
   its own; exec any binary it can write, including one named `claude`.
2. Set any environment variable on its processes, and run the real
   Claude Code binary.
3. Create nested user, mount, pid and network namespaces, with maps
   through subid-broker, and gain every capability there.
4. Fork, exit, double-fork to reparent, kill its own processes at any
   moment (a request's or call's client mid-request), and so
   recycle pids.
5. Pass fds over Unix sockets: a connection made by one process used by
   another, so the peer the listener sees is the connecting process.
6. Plant symlinks, rename and swap directories in its rw binds, which may
   lie under a ceiling root; race these against the broker's checks. That
   includes a directory that is a mountpoint in M1 (`/nix/store`,
   `/run/permissions`, a file bind's parent) on a filesystem it can
   write: from a nested user and mount namespace, after `pivot_root` and
   a lazy unmount of the old root, the kernel doesn't refuse the rename,
   as it checks only for mounts in the caller's own namespace.
7. Re-bind a granted mount in a nested mount namespace, keep files and
   cwds open on it, map it.
8. Connect to every socket it can reach, host socket addresses included,
   as often as it likes; hold connections, send nothing, send oversized or
   malformed requests, ask for `watch` streams and never read them.
9. Post notifications with any app name, icon and buttons, timed to the
   broker's; send anything as a request's or call's `reason`,
   parameters and arguments.
10. Request, call, release and status any grant by id; ask for any lease.
11. Write its own Nix store (`/nix` is a rw bind with the closure bound
    read-only over it), persistent across launches.
12. Send any packet on `eth0`, with any source and destination
    (`network.als`).

It can't: write the grant directory, reach `control.sock` or the
`.flatpak` instance dirs (not bound), change the proxy's rules, see host
processes (pid namespaces), or use setuid or file capabilities
(no_new_privs).

An assumption the models leave to a VM test: the sandbox processes hold no
CAP_NET_RAW or CAP_NET_ADMIN in the user namespace that owns the sandbox
netns (bwrap drops them), and a nested user namespace they create, with
every capability in it, owns no netns that `eth0` is in. So they open no
AF_PACKET socket on `eth0`, which could send what the `peer` program
parses differently from the host stack (`PACKET_VNET_HDR` checksum
offsets), and can't change the netkit device. `network.als` takes every
packet on `eth0` as the attacker's (move 12) but parsed as the programs
parse it. The test: `nix/checks/vm/launch.nix`, subtest "the sandbox
holds no CAP_NET_RAW or CAP_NET_ADMIN over its netns" (a packet socket
refused with and without `unshare --user --map-root-user`, `ip link set
eth0 down` refused, the socket bound as root of the host as the
control).

## Properties

Each is phrased so an assertion can state it. "Sandbox process": any
process whose principal is in the Sandbox domain, at any time.

### Structure (`structure.als`)

- S1. No sandbox process has a capability in the init user namespace or
  over any namespace it owns.
- S2. No sandbox process has a capability over N, M1, P or anything else
  U1 owns.
- S3. No sandbox process can join (setns) U1, N, M1, P, or any host
  namespace.
- S4. Every user namespace a sandbox process creates is strictly below
  U1, and maps only ids U1 maps (the subuid range and the user's own
  uid).
- S5. Every mount a nested mount namespace copies from M2 is locked: no
  sandbox process can unmount or move a bind to reveal what lies under it,
  `/run/permissions` included. Accepted: a grant propagated into a nested
  namespace after it was made isn't locked there and unmounts, revealing
  only the empty mountpoint in the grant directory; made private there, it
  keeps the grant's access past its end until its holders end, as any
  open file does (no `revoke()` in Linux, `docs/permissions.md`).
- S6. `control.sock` answers no request from a sandbox process, however it
  reaches the socket (a watch stream aside, which carries what
  `request.sock`'s does).
- S7. subid-broker writes a map only into a user namespace whose parent is
  the client's or below, for a client and target of the user's uid in a
  user namespace other than init; the map lands in that namespace even if
  the target moves on (unshare, exit and pid reuse) between check and
  write.
- S8. netns-netkit creates `eth0` only in a network namespace that isn't
  the caller's and over which the caller's uid holds every capability by
  the owner rule: the user namespace right below the caller's, on the way
  up from the one owning it, is the caller's uid's.
- S9. `share` takes effect only for a client in M1.
- S10. No sandbox process can create, rename or remove an entry of the
  grant directory, in any mount namespace.
- S11. An attach source is beneath a ceiling root reached without links or
  mount crossings, and its path is not a denied directory, beneath one, or
  above one; it carries no submounts; a read-only grant is mounted
  read-only, a directory nodev and nosuid. A ceiling root may be a
  glob's match, one the sandbox made where it writes.
- S12. No binary a host-side process execs with capabilities in a sandbox
  namespace (the broker's helpers, `ip` of the bwrap helper) is
  resolved in a mount tree the sandbox can swap a directory in (M1, M2
  and their copies): the broker's helpers are exec'd on the host's mounts
  and join M1 after, `ip` of the bwrap helper joins U1 and N only. A mount of
  its own at `/nix/store` didn't do it: the sandbox renames it from a
  nested namespace (Attacker 6).
- S13. Every peer check that reads `/proc/<pid>` is about the process the
  pidfd names: no answer is based on a recycled pid.
- S14. Nothing a sandbox process can write is read by a host process as
  the sandbox's identity (`bwrapinfo.json`, `info`, the daemon's
  config). The module's assertion refuses a bind holding a state dir or
  `$XDG_RUNTIME_DIR`, or in either's identity parts.
- S15 (`journal.als`): no entry a reader counts as a host helper's was
  written by a sandbox process. Read by `_NAMESPACE`, the host side's:
  the sandbox has no socket of it, and supervise's pump of the app's
  output logs to the sandbox's. Never by `SYSLOG_IDENTIFIER` or
  `COMPONENT`, nor by `_SYSTEMD_CGROUP` in one shared namespace (the
  plan, known findings): the cgroup is read by pid at flush time, so a
  sandbox process can hold a line until its pid serves a helper, and the
  pump stamps the app's lines as supervise's. `_SYSTEMD_USER_UNIT` and
  `_SYSTEMD_INVOCATION_ID` are the app's unit for `supervisor/` and
  `sandbox/` alike. The splash reads by namespace too: its steps and the
  warnings it labels with their identifier come from the host side's,
  what it shows of the sandbox's is the app's output (`startlog.go`).

### Protocol (`protocol.als`)

- P1. No grant without consent: every live grant was preceded by an Allow
  for its capability and parameters, from the notification or the window,
  or comes from the config as a standing grant with exactly its
  parameters that the user hasn't ended in this daemon's life. One the
  user revoked or released isn't granted again without asking until the
  daemon restarts.
- P2. A standing grant comes only from the config: no request, answer or
  event adds one, none is of type attach, and lease `standing` is never a
  request's or an answer's.
- P3. Never above the ceiling: a grant's parameters validate, match an
  instance the instances glob finds (host commands, host sockets), and
  its source passes S11 (attach), at grant time and again after a window
  narrows it. What a glob in the ceiling matches changes as the sandbox
  makes and renames folders: a folder is checked at mount time, and one
  renamed out of the matches stays mounted (P3mountedLeavesGlob).
- P4. A grant that ended is dead: no further delivery (its calls' units
  stopped and no call started under it, its host socket connections
  closed, attach detached in M1 and everywhere it propagated, before
  anything else, the holders' scan included).
- P5. After an attach grant ends, every sandbox process that still holds it
  where `/proc` shows it is listed as a holder: a thread's cwd, root or
  open file on the grant's mount or one propagated from it, known by the
  mount id and peer group read at attach (not by path, which the sandbox
  can rename, Attacker 6); a thread's cwd, root or open file on a detached
  mount of the grant's filesystem (an `open_tree` clone, a lazy unmount),
  a holder when its path names the grant's inode beneath the grant's tree
  and a possible holder otherwise; a mount namespace with a mount of the
  same filesystem and root, other than what the sandbox's own mount table
  has with that root once the grant is detached (another live grant's
  mount, a bind it started with; a read-only one covering read-only mounts
  alone); a mapping of one of the grant's files, from
  `/proc/<pid>/maps` by device, inode and path (`map_files` takes
  capabilities in the initial user namespace); a possible holder where the
  line of a mount or mapping of the grant's filesystem is past a megabyte,
  its root or path cut short, with the lines after it read all the same.
  Best effort: an fd queued in
  an `SCM_RIGHTS` message or registered with io_uring, a detached mount
  attached in a namespace no process is in, a mapping whose path can't be
  looked up beneath the grant, a process started after the scan listed
  the sandbox's processes, and what the 10 s scan doesn't reach hold it
  unseen, until the sandbox ends. Linux has no general `revoke()` and an
  open file keeps its mount alive, so ending the holders, at worst the
  sandbox, is the only way to take access back (`docs/permissions.md`).
- P6. Only host principals answer: a pending request is decided by the
  notification's own action (not within 1 s of it appearing) or by a
  `control.sock` client.
- P7. Consent text is the daemon's: the summary comes from the validated
  parameters and the resolved source; the reason and string parameters
  appear only quoted, without markup or control characters, and opaque
  ones only as a digest.
- P8. Retired with session leases (acbceda): a grant is the sandbox's,
  and no lease ends with a process.
- P9. A lock lease ends on Lock, LockedHint or PrepareForSleep, one whose
  grant is still being made live when the event comes included, and none
  is granted while the lock isn't watched.
- P10. The validity a call is given is at most the command's
  `maxValidity` and at most what's left of a duration lease.
- P11. Every grant ends with the daemon (call units by `BindsTo=`,
  connections with its process, attach by `ExecStopPost` or the next
  start's cleanup), with the sandbox, and with its instance (on the
  instance check's timer; no call starts on an instance that's gone).
- P12. After the daemon starts, the live grants are exactly the
  configured standing grants that pass P3 and the exclusive lock: a
  restart brings back the ones the user ended, and nothing else survives.
- P13. An exclusive instance is granted to at most one launcher at a time.
- P14. The sandbox can't keep the user from answering: one pending request
  per capability and parameters (4 per capability at most), three refusals
  in a row block it for 2 minutes, a request its caller withdrew by hanging
  up is no refusal, and a full `request.sock` leaves `control.sock` its own
  budget.
- P15. Retired with session leases (acbceda): a release from inside ends
  the grant.
- P16. A host command call runs only under a grant that covers it: one of
  its capability with exactly its bounding values, never one whose
  bounding values an answer changed. A `once` grant covers only the call
  it was made for, no request gets one, and it ends when that call is
  answered. A call's arguments are checked before the user is asked.
- P17. A connection to a host socket's address is spliced to the host
  socket only while a live grant of that capability and instance covers
  it; otherwise it is closed at once, and a grant's end closes what was
  spliced under it.
- P18. The host reaches a port of the sandbox only while a live grant of
  the `port` capability names it or a revoke of it is pending: a grant
  whose port the helper can't switch on isn't made, its end switches it
  off or, when the helper fails to, leaves it closing until a try in the
  background succeeds (so does a grant that switched its port on and then
  failed), and the ports of a crashed daemon stay on only until its
  cleanup runs, which tries until the helper revokes them. Once the helper
  revokes again, every closing port goes off.

### Launch (`launch.als`)

- L1. No process of the sandbox runs before U1's maps are written: a
  failed map write kills bwrap's child, so nothing runs as the overflow
  id. U1 maps exactly the subuid range plus the user's own ids; U2 maps
  exactly U1's.
- L2. netns-netkit creates `eth0` only in N (S8). Its other half retired
  with udhcpc (2026-11-12): the bwrap helper acted on the sandbox pid
  only once the root there was final, so udhcpc didn't start on the host
  tree; nothing the helper runs there now uses the root.
- L3. Retired with udhcpc (2026-11-12): udhcpc and its script ran in N,
  P and a mount namespace of their own with `net_admin` and `net_raw`
  alone. Without them nothing in the sandbox holds a capability in U1
  (S2).
- L4. The app and everything it starts hold no capability in U2:
  CAP_CHECKPOINT_RESTORE is dropped before the app runs, whether or not
  the pid could be set. Nor does the shell that starts the app and waits
  for it (`app-run.sh`), nor the systemd --user manager: once
  `app-pid.sh` set the pid, nothing in the sandbox holds a capability.
- L5. A re-entry joins U2, M2, P2, N, ipc, uts and cgroup of the app's pid,
  never U1 or M1, and holds no capability after its exec; both run with
  no_new_privs, set on the host before nsenter. The app's pid is the only process at `APP_PID`
  in a pid ns one below the sandbox's.
- L6. `--permissions` never enters the sandbox.
- L7. The broker's and the launcher's handle on the sandbox names the
  outer bwrap's child, in a mount namespace other than the host's, by
  pidfd taken and re-checked against `bwrapinfo.json`; it can't be
  redirected to a host process or a nested one.
- L8. The broker exits when the sandbox's pidfd turns readable, and stops
  restarting when it never finds one; subid-broker when bwrap exits, or at
  once when bwrap is gone already, and with the app's unit; what
  `netns-netkit up` left on the host (pins, registration) with
  `netns-netkit down`, the `ExecStopPost=` of the app's unit, or with the sweep of sandbox-uplink once
  the primary is gone (the pair goes with N); call units when the
  broker's unit stops.
- L9. `share` runs before the FHS env's bwrap copies M1, or the launcher
  goes on without attach (which the broker then refuses, P3).
- L10. No host-side step reads a host file into the sandbox, or writes
  one, through a path the sandbox can write: its home, its store, the
  binds of `~/.claude` and `~/.config/Claude` (`launch-host.als`). Nor
  does a bind's source lie on such a path: bwrap follows a link at a
  source, so a bind beneath a read-write bind's source would mount, at
  the next launch, whatever the sandbox linked there (CVE-2024-42472 in
  Flatpak). The module's assertion refuses those (not modelled;
  `testNestedBinds`).
- L11 (`launch-pid.als`): when `app-pid.sh`'s write to
  `ns_last_pid` succeeds, the app runs at `APP_PID` in P2 and keeps it,
  with the systemd --user manager (18) in P2: nothing else forks there
  between the write and the app's fork.

### D-Bus proxy (`proxy.als`)

The proxy (`cmd/dbus-proxy`) between the sandbox's clients and the bus,
under the static rules nixpak passes it. Its state: each client's calls
awaiting replies (`awaitBus`) and the calls to it awaiting its replies
(`awaitPeer`), the names' owners and what the proxy saw each unique name
own. The attacker is every client (any destination, any serial, any
reply, eavesdropping match rules); peers own names, call clients and
reply, asked or forged.

- D1. Nothing reaches a name or method outside the rules: a call reaches
  its destination only when the rules let the client call it there, by
  the name or by its owner's unique name.
- D2. A reply only answers a call let through: no two calls let through
  await replies on one serial, a reply reaches a client only for a serial
  awaiting one and, for a call to the bus, only from the bus, and a
  client's reply reaches only a peer whose call to it awaits one.
- D3. Retired with D-Bus grants (2026-11-04): a removed live rule set's
  clients were closed. Live rule sets aren't built
  (`docs/permissions.md`, D-Bus).
- D4. No eavesdropping: no client gets a call addressed to another.
- D5. A method no rule lists reaches no one. While the rules of no name
  list a method, no call of it by any client reaches a party, by a
  well-known or a unique name, however name ownership changes over time.
  This is D1 for a single method, and it covers the switches on the
  portal's OpenURI and Notification. The features `open-uri` and
  `notifications` (`nix/home/sandbox/dbus.nix`) each hold the only rule of
  the module that lists their method. So with `open-uri` off, the sandbox
  has no call that makes the host open, and fetch, a URI of its choosing.
  With `notifications` off, it has no call that hands the host
  notification server content to show. `testFeatures` checks that the
  proxy config then names neither interface anywhere, and `vm-launch`
  that the calls are refused. The second switch needs nothing more in the
  model: a rule for every member of an interface is a rule for each of
  its methods, and D5 holds for any method. `Properties.Get` and `GetAll`
  on the portal object are separate methods, listed either way. D5 has a
  limit, shown by a check that fails on purpose (`D5oneNameOnly`): the
  method has to be gone from the rules of every name its target owns. A
  rule of the consumer's own that lists it, or lets every call through,
  under a name the portal process holds, opens it again.

### Network (`network.als`)

The sandbox network on netkit, as built: the helper `netns-netkit`
(`cmd/netns-netkit`: `pair.go`, `addr.go`, `bpf.go`, the programs in
`netkit.bpf.c`), the uplink programs and `sandbox-uplink`
(`cmd/sandbox-uplink`: `uplink.bpf.c`, `attach.go`, `sandboxes.go`), and
the kernel. A netkit pair per launcher in L3 mode, both ends with policy
blackhole: the program `peer` on the sandbox end (attached through the
primary in the host netns), the program `primary` on the host end for
port forwarding, einat-ebpf for NAT on the uplinks with a program of ours
on tcx ingress ahead of it (pre) and one after it (post). The attacker is
both sandboxes (any packet, any source), every LAN host, every peer
behind another host device (a VPN, a container bridge), and the host
setup, which changes at any step: the ruleset, forwarding sysctls,
route_localnet, routes and the default route, attached programs, einat
running. Each check a program makes is a guard with a revert check. Six
guards were missing from the first design (below): the checks hold with
them, and their revert checks are that design.

- N1. No sandbox packet reaches local delivery on the host except on a
  flow the host started to that sandbox under a grant. `primary` records
  a flow only on a TCP SYN without ACK or a datagram of a connected UDP
  socket, so a listener of the owner answering a sandbox address that a
  bridge without rp_filter carried in starts none.
- N2. A sandbox packet leaves the host only through the einat uplink
  with the default route (the `gateways` map; the `uplinks` map, which
  sandbox-uplink fills only with uplinks that have pre, post and egress
  attached, tells the other uplinks, whose subnets `peer` drops, as the
  macvlan did), SNATed from that sandbox address, and
  never to a multicast or broadcast destination. Behind a full-tunnel VPN
  `peer` sends what the lookup routes into the tunnel out through the
  einat uplink with the default route (the `gateways` map) instead.
- N3. A packet from outside the host (LAN, VPN, container bridge)
  reaches a sandbox only reverse-NATed by an einat binding, on a flow
  that sandbox sent out itself (einat is endpoint-independent: any LAN
  host reaches a binding).
- N4. No packet of one sandbox reaches another directly; through the LAN
  it is N3.
- N5. Failures only narrow: N1 to N4 and N6 hold under every change of
  the host setup, a ruleset flush or FORWARD drop policy included
  (netfilter is on no path). A detached `peer` program passes nothing, a
  primary without forwarding (the lookup returns `FWD_DISABLED`) nothing
  but the copies of mDNS queries,
  an uplink without einat carries no sandbox packet and delivers none,
  an einat restart that puts einat ahead of pre lets no reply in until
  pre is ahead again, sandbox-uplink moving post and egress back after
  einat leaves no published uplink without them (it attaches a second
  instance before it detaches the old link), and an evicted flow gets no
  reply to the host.
- N6. Port forwarding only for granted ports: a packet from the host
  reaches a sandbox only on a flow to a port granted to it.
- N7. A revoked port carries nothing more: no sandbox reply on its flows
  reaches the host (as P4). `revoke` deletes its flows, and `peer` passes
  a reply only while the port is in the `ports` map.
- N8. A sandbox sends nothing to the mDNS group out but queries, and only
  with `permissions.network.mdns`: `peer` copies a query out of the uplink of the
  `gateways` map from the uplink address and port 5353, so no response,
  announcement or probe claims a name on the LAN, and none with an
  additional section: Apple's mDNSResponder reads an EDNS0 Owner option
  there, in any query, as the host of that MAC being back from sleep, and
  a sleep proxy then drops the records it answers with in its place
  (`mDNS.c`, `ProcessQuery` and `ClearProxyRecords`), which withdraws
  names as a response would. A query may carry known-answer records (RFC
  6762 section 7.1), which only suppress answers; avahi 0.8
  (`avahi_response_scheduler_suppress`) and mDNSResponder (`v4Requester`)
  suppress them toward the address of the querier, which the host and
  every sandbox share, so one sandbox can keep the others from an answer
  it names (a limit, not modelled). N2 and N5 take these
  copies as leaving from the uplink address. At most 10 a second leave per
  sandbox, after a burst of 20 (`MDNS_RATE`, `MDNS_BURST`; not modelled).
- N9. What reaches a sandbox from the mDNS group of the LAN is a response
  on the uplink of the `gateways` map, where its queries leave (per
  family; as N2, nothing of the subnet of another NIC, whose names and
  services it would hear otherwise), and only a sandbox with
  `permissions.network.mdns` gets it: pre copies responses to
  the primaries of the `mdns` map, marked, and `primary` passes them only
  when loaded with the constant `mdns`, which also covers a stale entry
  of the map whose ifindex another primary got (sandbox-uplink removes an
  entry whose ifindex names no primary). N3 takes these copies as
  the exception.
- N10. A VLAN tag reaches no sandbox, and nothing of a sandbox goes
  anywhere with one: `peer` and `primary` drop `skb->vlan_present`
  (netkit offloads the tag of a VLAN device on `eth0` to the skb), `post`
  drops it to a sandbox, and pre copies no mDNS response carrying one.
- N11. Flows of granted ports end: no sandbox reply reaches the host on a
  flow idle past its timeout (TCP an hour, UDP and a TCP flow the host
  sent a FIN on 2 minutes; only a packet of the host renews it, so the
  sandbox can't keep a flow alive by sending on it; the FIN mark stays
  until a SYN of the host starts the flow again), or one the host reset
  (`primary` deletes the flow of a TCP RST of the host) and hasn't sent on
  since. `peer` passes no TCP SYN without ACK on a flow: the sandbox opens
  no connection to the host, and a UDP reply only to a host socket
  connected to its address and port, so a socket bound to the port after
  the one of the flow closed gets nothing (not modelled).
- N12. Only processes of the owner of a sandbox reach its granted ports:
  `primary` compares `bpf_get_socket_uid` with the uid `up` stores in the
  `sandbox` map.
- N13. A LAN packet from a sandbox address reaches nothing while pre is
  attached, the host stack included: pre drops sandbox sources as well as
  destinations.
- N14. No sandbox packet reaches a link-local destination off the host
  (`169.254.0.0/16`, `fe80::/10`) or a known cloud metadata address
  (the ULAs of AWS, GCP, OCI and Scaleway, the CGNAT one of Alibaba, the
  public one of the Azure WireServer, `168.63.129.16`), so a cloud metadata service doesn't
  answer it with the credentials of the host: einat would NAT it to the
  host address.

Found by the model in the first design, each a counterexample there and
each built now:

1. Source spoofing (N2, N3): without a source check a sandbox sends
   with the address of the other sandbox; einat binds it to that address
   and the LAN reply goes to the other sandbox. `peer` drops sources other
   than the sandbox address. (The flow maps are per sandbox and keyed
   without its address, so spoofing reaches no flow of another.)
2. A VPN holding a route (N2): redirecting to the default-route device
   sends sandbox traffic into the tunnel un-NATed. `peer` redirects only
   to an ifindex in the `uplinks` map, the einat uplinks sandbox-uplink
   publishes, and sends what the host routes elsewhere through the uplink
   with the default route in the `gateways` map.
3. einat stopped or restarting (N2, N5): `bpf_redirect_neigh` still runs
   the uplink egress hooks, but with einat detached the packet leaves
   with its link-local or ULA source. A program after einat on uplink
   egress drops sandbox sources (`egress`).
4. Forwarded packets to a forwarded port (N3): a container on a host
   bridge or a VPN peer addresses the sandbox prefix; with forwarding on
   for its device and a permissive ruleset the host forwards it to the
   primary, and a `primary` that took it for the host would pass it.
   `primary` requires `skb->sk`, so it passes only packets the host
   itself sent.
5. pre detached while post stays (N3): a LAN host addresses the sandbox
   prefix and post redirects it. pre marks what it passed (two words of
   `skb->cb`, which survive einat, so the mark of the host stays as it
   came) and post redirects only marked packets.
6. Revoke (N7): with flows recorded on grant and left at revoke, replies
   on a recorded flow reach the host after the grant ended. `revoke`
   (`bpf.go`) deletes the recorded flows of the port.

The first design also redirected only to the default-route device. The
code redirected to every einat uplink for a while, and the `uplinks` map
alone kept N2 as it read then; the subnets of a second NIC (storage, a
BMC) were in reach NATed, so N2 now names the gateway uplink
(`GatewayOnly`).

Also from the model: einat attaches first when it starts, so after a
restart it runs ahead of pre, and pre drops every reverse-NATed reply
(it sees the sandbox prefix) until the loader puts pre ahead again. Fails
closed (N5); sandbox-uplink follows einat, checking the order every half
second (`cmd/sandbox-uplink/attach.go`, `sync`).

Known limits, not modelled:

1. einat filters endpoint-independently (N3): once a sandbox sent out
   from a port, any LAN or internet host reaches that binding, as with
   any endpoint-independent NAT.
2. The neighbour limit (`NEIGH_RATE`, `NEIGH_BURST` in `netkit.bpf.c`)
   covers next hops on the subnet of the gateway uplink. What the host
   routes through another device (a VPN) goes out through that uplink
   to its gateway; with no gateway there (a default route on the link),
   `peer` redirects with no next hop, so the destination is its own
   next hop and each one a neighbour entry, outside the limit.
3. The registration map holds 1024 entries, two a sandbox: 512
   sandboxes, 32 users at the per-uid limit of 16. An `up` past that
   fails to register.

## Not modelled

To confirm (plan Open 2):

1. Kernel bugs: in user namespace, mount, pidfd and KVM code; the models
   take the man pages as the kernel's behaviour.
2. The host compositor, the portals, and the notification daemon beyond
   what the proxy's rules let through, and Wayland itself.
3. A compromised host user, host Claude Code included: it owns U1 and
   everything below it by the owner rule.

A launcher with `permissions.network.enable` off: every sandbox in
`network.als` has a netkit pair, so N1-N14 say nothing about one without.
The VM test checks that its netns holds `lo` alone, with no route and no
pair on the host (`nix/checks/vm/launch.nix`, "a launcher without a
network or the open-uri and notifications features"). No model states
that such a launcher, with `open-uri` and `notifications` off as they then
are unless set (D5), has no way left to make the host fetch something.
The ways that remain are outside the models or are the user's to give: a
host command or host socket granted through the broker (`request-send`
sends HTTP requests on the host), and bus rules of the consumer's own
(the limit of D5). The tray is no call by the sandbox that a rule could
refuse. The desktop calls the tray item and the app replies, which D2
lets through as the reply to a call that awaits one, and the models say
nothing about what a reply contains. So the module refuses
`features.tray` on such a launcher instead (`testTrayAssertion`).

Also left out: host commands' and host sockets' own code (trusted host
code the config declares; a host command's description reaches Claude
as text), what a host socket's server does with the bytes spliced to it, the network beyond the host's uplinks
(LAN peers), side channels,
timing beyond the fake clock (plan decision 2026-10-31), and resource
exhaustion of the host other than the broker's budgets. Taking back
access a holder already has after a grant ends: Linux has no general
`revoke()`, so the models ask only that holders are listed (P5) and
that ending them ends it. The window's
overview of static access (binds, ceilings, standing grants) is
read-only and carries no consent, and the recent-decisions log, in the
daemon's memory only, decides nothing. A ceiling root
on a host mount that aliases a denied directory (a ceiling on `/mnt/home`
where that's a bind of `/home`) gets a denied directory past the path
check: that's the user's own mount and ceiling configuration.

## Model files

| file | step | properties |
|---|---|---|
| `sandbox.als` | 1 | shared base: signatures and kernel facts, no sandbox claims |
| `structure.als` | 2 | S1-S14 (S7's race and S13 need two states) |
| `protocol.als` | 3 | P1-P18 (P8 and P15 retired; `protocol-consent.als`, `protocol-life.als`, `protocol-calls.als`, `protocol-tree.als`, `protocol-window.als`) |
| `launch.als` | 4 | L1-L10 (with `launch-fhs.als`, `launch-reentry.als`, `launch-host.als`), and S12 for the launch's `nsenter`s |
| `launch-pid.als` | journal-systemd | L11: the app's pid with a systemd --user manager in P2 |
| `journal.als` | journal-systemd | S15: the journald namespaces' entries, the helpers' against the sandbox's |
| `network.als` | netkit | N1-N14: the network on netkit, each with a run for its premise and a revert check per guard enforcing it |
| `proxy.als` | | the D-Bus proxy's system; `proxy-checks.als` checks D1, D2, D4 and D5 (D3 retired), each with a run for its premise and a revert check per guard enforcing it |

The proxy's Go tests run `proxy.als`'s actions as a `rapid` state machine
against the proxy between a real `dbus-daemon` and clients speaking the
wire (`cmd/dbus-proxy/machine*_test.go`): clients connect, say Hello and
hang up, call names allowed and hidden with fresh, reused and forged
serials, call the bus (owners, names listed, owned, released and started,
match rules eavesdropping or not, `BecomeMonitor`, a second Hello) and
reply, asked or not; services take and release names, call clients,
reply, forge replies (to a start the bus holds pending too) and
broadcast. After every step what arrived at each end, the connections
closed and every name's owner match a reference model. A second machine,
`cmd/dbus-proxy/internal/judge/machine_test.go`, drives one connection's
judge without sockets, the bus a queue answered in order, so replies and
owners' changes interleave in any order: the client says Hello and calls
names and peers, names change hands, and the bus answers one message at a
time or forges replies. It checks D1 (calls and NameOwnerChanged) and D2
after every step. Both machines also send messages generated from the
D-Bus specification's grammar (`cmd/dbus-proxy/internal/gen`), valid and
broken, and predict the proxy's verdict with a model of the
specification written from it alone (`cmd/dbus-proxy/internal/spec`),
not with the proxy's parsers. The end-to-end machine has calls and replies between
clients, which `proxy.als` has between a client and a peer only.

The broker's Go tests run the protocol model's actions as `rapid` state
machines against the broker (`cmd/permissions-broker/machine*_test.go`,
and live against the work launcher's daemon in the VM test,
`live*_test.go`), and compare it with a reference model
(`machine_model_test.go`) after every step. They check P1, P2, P3, P4,
P6, P7, P9, P10, P11 (the daemon's restart), P12, P13, P14, P16 and P17,
and S6 and S9. P18 has a machine of its own (`ports_machine_test.go`):
port requests answered, releases, revokes, time passing, the helper
failing to grant, to print the addresses, to revoke or to revoke all and
recovering, a crash with its cleanup,
against a fake `netns-netkit`. Model actions without a machine action: `startCall` and
`answerCall` apart (a machine's call runs to its answer in one step, so
a call waiting for its slot or running across a revoke is left to
`TestCallEndedBeforeStart`, `TestNoOutputAfterEnd` and `TestCallUnit`),
`instanceGone` (the machines set `instanceEvery` to 1000 h;
`TestInstanceGone`), `mature` and `forge` (`cmd/permissions-broker/internal/notify/notify_test.go`), `withdraw`
(`TestCallerHangUp`, `TestMCPCancelWithdraws`), `env`'s
renames (`attach_test.go`, `swap_test.go`), `stopPost` on its own
(`Restart` runs the start's cleanup instead) and `sandboxEnd`. The live
machine also has no `Advance` (`tick`, `expire`, `unblock`), `Instances`
or `OtherLauncher`.

`sandbox.als` has principals, processes (`var`: namespaces, ids,
capabilities, parent and pid change), user namespaces with parent, owner
and map, the other kinds with their owning user namespace, capabilities,
files, mounts with flags, and sockets with the peer checks their listener
does. Its facts are the kernel's: the user namespace tree and map rules,
`cap_capable()`'s walk (a process has every capability in a namespace
whose parent it is in with the owner's euid, and in all below), setns'
requirements, pid namespace visibility, kill's rule, MNT_LOCKED. Its
checks only test that encoding, and fail when the walk is broken (tried
by dropping the owner rule's parent condition).

## Leads for steps 2 to 4

Found while reading the code for this inventory; each should come out of
a model as a counterexample (`expect 1` until triaged in step 5).

1. Gone with the members' scan by namespace
   (`cmd/permissions-broker/members.go`): re-entries are not descendants
   of the sandbox's pid, as `--shell` (and anything it starts) runs below
   a host `nsenter`, so a scan by ancestry listed no holder for a
   `--shell` process with its cwd on a grant, against P5. The scan now
   takes every process whose user namespace, or the one owning its mount
   namespace, is U1 or below it, whoever its parent is, so a re-entry is
   listed and ended like any other (`TestHoldersReentry`). The launcher
   still finds the app by ancestry (`internal/sandbox`, `AppPid`), which
   is right there: a re-entry is never the app.
2. Gone with session leases (acbceda): `sessionOf` walked past the
   sandbox into the host for a re-entry. Fixed before that by stopping
   at the first process outside the sandbox's user namespaces.
3. `watch` is served before `handleControl`'s user-namespace check
   (`broker.go:292`), on both sockets. Harmless today (the events carry
   only kinds and ids, which `request.sock`'s `watch` gives too), but S6
   holds only because of that.
4. `share` is accepted from any process in M1. Harmless (idempotent),
   noted for S9.
5. Settled with `nix/checks/execsites` (the flake check `host-execs`):
   S12 holds because each host-side exec with capabilities resolves its
   binary on the host's mounts, which nothing asserted; a helper added
   later that execs after joining M1 would run the sandbox's code with
   full capabilities in U1. The check reads the Go sources of every
   binary. A function that names nsenter must be listed with what it does:
   one that keeps capabilities through nsenter's exec joins only the
   user, net and uts namespaces, each by a pinned fd; the re-entry, which
   does join the app's mount namespace and execs a path there, keeps
   none (`--preserve-credentials` without `--keep-caps`, under
   `--no-new-privs`); `setns` is called by `enterM1` alone, and what
   calls that (`make-shared`, `move-tree`, `detach`) reaches no exec
   through its package. It reads syntax, so an exec behind an interface
   or in another package's function isn't seen
   (`S12anyHelperFromHost`, `S12laterUnchecked` in `structure.als`).
