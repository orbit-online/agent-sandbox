# Sandbox threat model

These [Alloy 6](https://alloytools.org/) models describe what a compromised sandbox can do
and which checks protect the host and other launchers. Start with the [principals](#principals)
and [attacker](#attacker) to see who controls each process. The [crossings](#crossings-and-peer-checks)
list how processes on opposite sides of a boundary identify each other.

Run `models/check` from the repository root. For options, run `models/check --help`.
On a `check`, `expect 1` means the model expects a counterexample. On a `run`, it means
the scenario should be possible. Read the comment above each command for the property it tests.

The [properties](#properties) use the same IDs as the model files and Go tests.

| Prefix | Scope |
|---|---|
| S | Sandbox structure |
| P | Permissions protocol |
| L | Launch |
| D | D-Bus proxy |
| N | Netkit network |

## Principals

The model trusts the following host processes. Unless specified, they run as the host user
(UID 1000 in the examples) in the initial namespaces.

1. **Host user** launches the sandbox and answers requests from a host terminal or desktop.
2. **Permissions broker** runs as a transient user unit for each launcher. It handles requests
   on `request.sock`, host controls on `control.sock` and connections to declared host sockets.
   It applies standing grants at startup and runs host commands. Its helpers start on host mounts
   with all capabilities in the user namespace that owns M1. Except for `clone-tree`, they then
   join M1 and resolve only the grant directory there.
3. **Permissions window** uses `control.sock` to answer requests, revoke grants and terminate holders.
4. **Notification daemon** displays the broker's prompt and reports the selected action.
   The sandbox can also send notifications through the portal.
5. **dbus-proxy**: the session-bus proxy nixpak starts, in a bwrap of its own, with rules fixed at start (D1-D5).
6. **Launcher**: `cmd/launcher` and nixpak's launcher. What they do in the home and store of the sandbox runs
   confined (`state.sh` in a bwrap with only its closure and those directories). Re-entries (`claude://`,
   `--shell`) and `--permissions` go through it.
7. **subid-broker**: a unit of its own, bound to the app unit. Exits when bwrap does, or at once if bwrap is gone
   already; a launcher that gives up on its socket stops the unit, so the broker can't watch whatever takes the pid
   next (L8window). Writes uid and gid maps for user namespaces in the sandbox. Once per launch attaches the mounts of
   the launcher into M2 and remounts its root read-only, through a helper with every capability in U1 that joins M2.
8. **netns-netkit**: setcap `cap_net_admin` and `cap_bpf`, setgid `sandbox-uplink`; refuses callers outside group
   `users`. Creates the netkit pair, attaches its programs, registers the addresses of the sandbox, grants ports.
9. **Call units**: one transient user unit per host command call, bound to the unit of the daemon, with the timeout of
   the command; runs the declared command with the call on stdin.
10. **Host targets**: what host commands and host sockets reach (a VM, the server of a host socket), reached only
    through a call unit or a connection the daemon splices.

The attacker controls the following sandbox processes. They run as UID 1000 unless specified.

11. **bwrap's init and the FHS env script**: in U1, N, M1, P, without capabilities. The script runs the launcher's
    bwrap in mode parent, which sends `share`.
12. Retired (udhcpc).
13. **The app**: in U2, N, M2, P2 at pid `APP_PID`.
14. **Agent sessions** and what they spawn: shells, the local MCP servers, the `permissions` MCP server, anything the
    agent runs.
15. **Nested**: anything the above start in user, mount, pid or network namespaces of their own, with maps from
    subid-broker.
16. **Re-entries**: `claude://` and `--shell`, under no_new_privs set on the host, joined into the namespaces of the
    app by `nsenter` from the host. Inside once joined, but their parent is a host process.

17. **journald@<sandbox> and @<sandbox>_sandbox**, host side: two journald namespaces per launcher, root, the second
    only with `permissions.journal` host. The host side one takes entries from the host helpers through systemd-cat,
    the sandbox one from the sandbox, the stream of the app among it. Trusted fields come from the credentials of the
    sender and from `/proc/<pid>` by pid (systemd 260.5 has no pidfd in journald).
18. **systemd --user manager**, sandbox side: uid 1000 in U2, M2, P2 like the app, started by `app-run.sh` after the
    fork of the app (L11), which then joins it as the scope `<app>.scope`; no D-Bus. Its units come from the home of
    the sandbox, so it is the attacker's. It adds no crossing beyond the journal: everything it reaches the sandbox
    reaches already. It runs in U2: in U1 the jobs the app asks for would hold the owner capabilities over U2, M2 and
    P2 (B2). The launch needs it, and so the cgroup2 of the host with `nsdelegate`, or the launcher refuses.
19. **sandbox-uplink**, host side: a system service with CAP_BPF and CAP_NET_ADMIN alone. Keeps `pre`, `post` and
    `egress` around einat on every uplink and removes what sandboxes that are gone left. Its programs parse every
    packet of the uplinks; the service reads none.
20. **einat**, host side: einat-ebpf, unmodified, NAT44 and NAT66 of the sandbox blocks. Its programs parse every
    packet on the uplinks, from the LAN and from the sandboxes.
21. **journald of the sandbox**, sandbox side, with `permissions.journal` sandbox or volatile: a unit of 18, uid 1000
    without capabilities, storing in `journal/` of the state dir or in the `/run` of the sandbox. The app writes its
    output to its stdout socket. It belongs to the attacker, and so do the files it writes.

## Namespaces

```
init userns (host): supervise, nixpak's launcher, dbus-proxy, bwrap and its helper, netns-netkit, subid-broker, the
│                   broker and its helpers, journald, einat, sandbox-uplink
│
└─ U1  nixpak's bwrap: 0-999 and 1001-65535 to the subuid range of the user, 1000 to 1000 (gids likewise, 100)
   │  owns N (lo, and eth0, the netkit peer), M1, P, ipc, uts, cgroup (rooted at sandbox/ of the app unit)
   │  runs bwrap's init and the FHS env script, without capabilities
   │
   └─ U2  the FHS env's bwrap: every id of U1 as itself
         owns M2 (a copy of M1), P2
         runs the app at APP_PID, its sessions, shells and MCP servers, the re-entries, systemd --user, and the
         namespaces they create
```

| ns | owner userns | who has capabilities over it |
|---|---|---|
| U1 | init, uid 1000 | every host process of uid 1000 (owner rule); bwrap before it drops them; `ip` of the bwrap helper before the app starts; the helpers of the broker |
| N, M1, P, ipc, uts, cgroup | U1 | as U1; netns-netkit creates `eth0` in N from init |
| U2 | U1, uid 1000 | every process of uid 1000 in U1 or init; `app-pid.sh` with CAP_CHECKPOINT_RESTORE until it execs into `app-run.sh` |
| M2, P2 | U2 | as U2; `/run/permissions` in M2 is a slave of M1 |
| U3... | U2 or below | the sandbox, fully |

The uid and gid of the user map to themselves, so what the app writes to host paths is the user's. The time
namespace stays the host one: joining it needs CAP_SYS_ADMIN in init, so the re-entries skip it.

## Crossings and peer checks

| crossing | listener | reachable from | checks |
|---|---|---|---|
| `request.sock` | broker | M1, M2 and copies; the host | `SO_PEERPIDFD`, peer alive after the read; 64 connections, 10 s, 1 MiB; `share` only from M1; the arguments of a call against its schema before asking |
| `control.sock` (0600, not bound) | broker | host only, unless a bind or ceiling exposes it | same user namespace as the daemon, except `watch`, which both sockets serve and which carries only kinds and ids (S6) |
| host socket addresses | broker | M1, M2 and copies | none of the peer: a grant is the sandbox's. Spliced only while a live grant covers it; bytes only; 64 connections per address |
| `/run/subid-broker.sock` | subid-broker | M1, M2 and copies | `SO_PEERCRED` and `SO_PEERPIDFD`; client and target owned by that uid, checked against their pidfds; target below the client; the kernel then checks the map |
| netns-netkit | netns-netkit | callers in group `users` on the host | the target process owned by the caller, by pidfd; its netns owned by a user namespace below the caller, the one right below owned by the caller uid |
| the session bus | dbus-proxy | M1, M2 | the fixed rules (D1-D5) |
| the netkit pair (`eth0`) | `peer` and `primary` | N | N1-N15 |
| `/run/sandbox-uplink` | sandbox-uplink, netns-netkit | group `sandbox-uplink` on the host; not bound | the modes of the pins (`internal/uplink`); netns-netkit acts only on the dirs of the caller uid |
| notifications | notification daemon | host, and the sandbox through the portal | random action keys per notification; signals only from the current owner of the name; an action within 1 s ignored; the portal keys the notifications of the sandbox by app ID, so it can't replace or close the broker's |
| `bwrapinfo.json`, `info` | read by broker and launcher | host only | the child pid in a mount ns other than the reader's; pidfd taken, file re-read |
| grant directory entries | broker, on the host | read through the ro bind | no links followed, random names; in M1 the helpers open the directory without links and check it is the host directory and a mount root |
| attach mounts | the helpers of the broker | M1, propagated to M2 | S11 |
| the config of the daemon | Home Manager, in the host store | host only | nothing writes it at runtime |
| helper binaries | nsenter, setpriv, ip | the host mounts | never resolved in M1 or M2 (S12; `nix/checks/execsites` keeps later ones to it); what runs with capabilities in a sandbox namespace runs with an empty environment, as the PATH of the sandbox may name a directory it writes |
| a source or mount point of the mount list | subid-broker's helper | the sandbox, where it writes the directory holding the source, and a sandbox sharing a read-write bind, by a rename | L15: no link followed (`internal/nofollow`): one before the last name fails the attach, one at the last name of a source is attached as the link, one at the last name of a destination gets the mount on top of it; a destination is walked from the root of M2, again after the move and before the remount; the source against the refusals of the module, on its path |
| a source of the mount list with `missing = "create"` | the launcher, then subid-broker's helper | another host user, where every user writes the directory holding it (`/tmp`) | L17: refused unless a folder of the user, checked on the fd of the open (`internal/nofollow`); the scratchpad lies directly in the sticky `/tmp`, so nobody else renames or removes it before the attach |
| a source of a bind bwrap mounts: `/nix`, the store; a home dir the state script binds; an identity file the launcher writes | nixpak's bwrap or that of the state script, following a link there; the launcher, following a link above the file | the sandbox, where it writes the directory holding the source | the module refuses one beneath the source of a read-write bind (L10); the store beneath `/nix` aside, which the launch checks itself. Not covered: a source beneath a folder the ceiling lets the user grant read-write |
| a re-entry | the launcher | U2, M2, P2 | the filtered environment, the standard streams and, on a terminal, its session; no other descriptor. TIOCSTI on that terminal needs CAP_SYS_ADMIN while `dev.tty.legacy_tiocsti` is off, as NixOS kernels have it (`vm-launch` checks it) |
| the pid of the app | the init of the FHS env, with CAP_CHECKPOINT_RESTORE | P2 | dropped before the fork of the app (L4, L11) |
| the output of nixpak's launcher, a pipe to supervise | supervise | everything in the sandbox: the follower of the output of the app in the journal, `app-run.sh`, the manager, any process that inherits or opens it | text alone: its first ready line ends the splash, its tail shows on a failure; logged nowhere (S15). Only processes of the current run write it, and the follower shows only the lines past a cursor taken before the app writes (L18, L19) |
| journal sockets of the `_sandbox` namespace (0666), with `permissions.journal` host | journald (17), root | M1, M2 and copies; the host side sockets aren't bound | trusted fields from the credentials and `/proc/<pid>` at flush, so a recycled pid lends the cgroup of a host process (S15); fields with a leading `_` refused from uid 1000; the size cap and rate limits of the namespace. The first root daemon the sandbox feeds directly; a flood rotates only its own namespace |
| journal storage, both namespaces, ro, with `permissions.journal` host | journald | the sandbox reads both | none: the helpers' messages, command lines and host pids, and in every entry the hostname, machine id and boot id of the host |
| journal storage of the sandbox, `journal/` of the state dir at `/var/log/journal`, rw, with `permissions.journal` sandbox | the mount list (L15) | the sandbox writes it as it likes, links included | nothing on the host reads it: the launcher reads the namespace of the host side alone (`startlog.go`, S15, L19). A user who reads it with `journalctl --directory` has journalctl parse files the sandbox wrote, entries and trusted fields of its choosing. Its size is the sandbox's, as that of its home |
| the home, store and binds the launcher writes, at the sources of their mounts | the launcher | the sandbox writes them, links included | `state.sh` in a bwrap of its closure and those directories; files replaced by rename; a store dir that is a link stops the launch |
| the sources of `/etc/hostname` and `/etc/machine-id` in the mount list | the launcher, before bwrap starts | the sandbox, where a config puts a source in a directory it writes | L10: read by the link rule of L15, a link at the last name left unread; only a hostname or 32 hex digits reach the sandbox, as its hostname and the name of its journal folder |
| `/nix/store` where the sandbox runs | a mount of its own | the sandbox writes beside the binds and can rename it from a nested namespace | nothing host-side resolves a path there; a store dir other than the recorded one (device and inode) is deleted and synced afresh |

## Trust boundaries

- **B1. Host and sandbox.** Sockets, mounts, proxied D-Bus traffic, the netkit pair and host
  `nsenter` calls cross the boundary between the host and U1 or its descendants.
- **B2. U1 and U2.** U1 owns N, M1 and P. Processes in U2 have no capabilities over them.
  Starting the FHS environment and propagating mounts under `/run/permissions` cross this boundary.
- **B3. Launchers.** Each launcher has its own namespaces, state directory, broker and, when enabled,
  netkit pair and addresses. Launchers share the user's runtime directory and exclusive instance locks.
- **B4. Consent.** The sandbox can display notifications through the portal. It has no direct
  access to the other interfaces the host notification server exports.

## Attacker

Assume the attacker controls principals 11, 13–16 and 18 and can do all of the following.

1. Run any code as uid 1000 in U1 (no capabilities), U2, or a namespace of its own; exec any binary it can write.
2. Set any environment variable on its processes.
3. Create nested user, mount, pid and network namespaces, with maps through subid-broker, and gain every capability
   there.
4. Fork, exit, double-fork to reparent, kill its own processes at any moment, and so recycle pids.
5. Pass fds over Unix sockets, so the peer a listener sees is the connecting process.
6. Plant symlinks, rename and swap directories in its rw binds, which may lie under a ceiling root, raced against
   the checks of the broker. That includes a directory that is a mountpoint in M1 (`/nix/store`, `/run/permissions`):
   from a nested user and mount namespace, after `pivot_root` and a lazy unmount of the old root, the kernel doesn't
   refuse the rename, as it checks only for mounts in the namespace of the caller.
7. Re-bind a granted mount in a nested mount namespace, keep files and cwds open on it, map it.
8. Connect to every socket it reaches, as often as it likes; hold connections, send nothing or garbage, ask for
   `watch` streams and never read them.
9. Post notifications with any app name, icon and buttons, timed to the broker's; send anything as `reason`,
   parameters and arguments.
10. Request any lease and attempt to use, release or inspect any grant by ID.
11. Write its own Nix store, persistent across launches.
12. Send any packet on `eth0`, with any source and destination.

It can't write the grant directory, reach `control.sock` or the `.flatpak` instance dirs, change the rules of the
proxy, see host processes, or use setuid or file capabilities (no_new_privs).

An assumption the models leave to a VM test: the sandbox holds no CAP_NET_RAW or CAP_NET_ADMIN over the netns of
`eth0`, nested user namespaces included. So it opens no AF_PACKET socket there, which could send what `peer` parses
differently from the host stack (`PACKET_VNET_HDR` checksum offsets), and can't change the netkit device. The test:
`vm-launch`, "the sandbox holds no CAP_NET_RAW or CAP_NET_ADMIN over its netns".

## Properties

Each is phrased so an assertion can state it. "Sandbox process": any process whose principal is in the sandbox
domain, at any time. Retired numbers stay unused: L3, P8, P15, D3.

### Structure

- S1. No sandbox process has a capability in the init user namespace or over any namespace it owns.
- S2. No sandbox process has a capability over N, M1, P or anything else U1 owns.
- S3. No sandbox process can join U1, N, M1, P, or any host namespace.
- S4. Every user namespace a sandbox process creates is strictly below U1, and maps only ids U1 maps.
- S5. Every mount a nested mount namespace copies from M2 is locked, `/run/permissions` included. Accepted: a grant
  propagated into a nested namespace after it was made isn't locked there; made private there, it keeps its access
  past its end until its holders end (no `revoke()` in Linux, `docs/permissions.md`).
- S6. `control.sock` answers no request from a sandbox process, however it reaches the socket. A watch stream is
  served before the check, on both sockets, and holds only because its events carry kinds and ids alone, which the
  one of `request.sock` gives too.
- S7. subid-broker writes a map only into a user namespace whose parent is the client or below, for a client and
  target of the uid of the user outside init; the map lands there even if the target moves on between check and write.
- S8. netns-netkit creates `eth0` only in a netns that isn't the caller's and over which the caller uid holds every
  capability by the owner rule.
- S9. `share` takes effect only for a client in M1.
- S10. No sandbox process can create, rename or remove an entry of the grant directory, in any mount namespace.
- S11. An attach source is beneath a ceiling root, reached without a link before its last name (a link at the last
  name is the source, as the link), and is nothing the one rule of `internal/denied` refuses, as the path is written:
  at or above `$XDG_RUNTIME_DIR` or the state root, in the `.flatpak` or `agent-sandbox` dir of the runtime dir, or in
  the state root outside the sandbox's own state dir;
  the mounts beneath it are part of it. On every mount of the tree as cloned, a read-only grant is read-only, every
  grant nosuid, and nodev unless it is a device node. A ceiling root may be the match of a glob, one the sandbox made
  where it writes.
- S12. No binary a host process execs with capabilities in a sandbox namespace is resolved in a mount tree the sandbox
  can swap a directory in: the helpers of the broker are exec'd on the host mounts and join M1 after; `ip` of the
  bwrap helper joins U1 and N only. A mount of its own at `/nix/store` doesn't do it (Attacker 6).
  `nix/checks/execsites` reads the Go sources, so an exec behind an interface or in another package isn't seen
  (`S12anyHelperFromHost`, `S12laterUnchecked`).
- S13. Every peer check that reads `/proc/<pid>` is about the process the pidfd names.
- S14. Nothing a sandbox process can write is read by a host process as the identity of the sandbox
  (`bwrapinfo.json`, `info`, the config of the daemon). The module refuses a bind by the same rule as S11. A tmpfs or
  a sysfs has no source: the module checks none, and the attach takes none (`S14revertSourceOnlyForBind`).
- S15. No entry a reader counts as a host helper's was written by a sandbox process. Read by `_NAMESPACE`, the host
  side one: the sandbox has no socket of it. Never by `SYSLOG_IDENTIFIER` or `COMPONENT`, nor by `_SYSTEMD_CGROUP` in
  one shared namespace (known findings): the cgroup is read by pid at flush, so a sandbox process can hold a line
  until its pid serves a helper. The launcher logs none of the output of nixpak's launcher, which would pass for its own
  lines (`S15pumpRevert`); the app writes its stream into the journal of the sandbox itself, as any process there
  can.

### Protocol

- P1. No grant without consent: every live grant was preceded by an Allow for its capability and parameters, or is a
  standing grant from the config that the user hasn't ended in the life of this daemon.
- P2. A standing grant comes only from the config: no request, answer or event adds one, none is of type attach.
- P3. Never above the ceiling: the parameters of a grant validate, match an instance the glob finds, and its source
  passes S11, at grant time and again after a window narrows it. A folder renamed out of the matches of a glob stays
  mounted (`P3mountedLeavesGlob`).
- P4. A grant that ended is dead: its call units stopped and no call started under it, its connections closed, its
  attach detached in M1 and everywhere it propagated, before anything else.
- P5. After an attach grant ends, every sandbox process that still holds it where `/proc` shows it is listed as a
  holder, by the mount ids and peer groups of its tree read at attach (not by path, Attacker 6): a cwd, root, open file
  or mapping on a mount of it, on a mount propagated from one or on a detached mount of its filesystems, and a mount
  namespace with a mount of it.
  Best effort, with the limits `docs/permissions.md` (Mounts) lists.
- P6. With TOTP off, only host principals answer: the action of the notification itself (not within 1 s of it appearing) or a
  `control.sock` client.
  With [TOTP enabled](../docs/permissions.md#authenticator-approvals), the broker also accepts
  a code from the sandbox for the pending desktop request. The agent is trusted to describe the grant
  and submit the code for the intended ticket. `totp.als` models the extra consent path
  separately, treating successful verification as possession of a time step. It checks that
  only live tickets receive approval and that accepted steps strictly increase even when
  the phone and host clocks differ by one step. A desktop answer and a code cannot both
  resolve a request. The Go tests exercise competing answers, notification dismissal,
  expiry, concurrent brokers and rate limiting.
- P7. Consent text is the daemon's: the summary comes from the validated parameters and the resolved source; the reason
  and string parameters appear only quoted, without markup or control characters, opaque ones only as a digest.
- P9. A lock lease ends on Lock, LockedHint or PrepareForSleep, also while its grant is being made live, and none is
  granted while the lock isn't watched.
- P10. The validity a call is given is at most `maxValidity` and at most what is left of a duration lease.
- P11. Every grant ends with the daemon, with the sandbox, and with its instance; no call starts on an instance that is
  gone.
- P12. After the daemon starts, the live grants are exactly the standing grants that pass P3 and the exclusive lock.
- P13. An exclusive instance is granted to at most one launcher at a time.
- P14. The sandbox can't keep the user from answering: one pending request per capability and parameters (4 per
  capability), three refusals in a row block it for 2 minutes, a withdrawn request is no refusal, and a full
  `request.sock` leaves `control.sock` its own budget.
- P16. A host command call runs only under a grant of its capability with exactly its bounding values, never one whose
  bounding values an answer changed. A `once` grant covers only the call it was made for. The arguments of a call are
  checked before the user is asked.
- P17. A connection to a host socket address is spliced only while a live grant covers it; otherwise it is closed at
  once, and the end of a grant closes what was spliced under it.
- P18. The host reaches a port of the sandbox only while a live grant names it or a revoke of it is pending: a port the
  helper can't switch on isn't granted, and a port it fails to switch off stays closing until a retry succeeds, also
  after a crash of the daemon until its cleanup does.

### Launch

- L1. No process of the sandbox runs before the maps of U1 are written: a failed write kills the child of bwrap. U1
  maps exactly the subuid range plus the ids of the user; U2 maps exactly those of U1.
- L2. netns-netkit creates `eth0` only in N (S8).
- L4. The app and everything it starts hold no capability in U2: CAP_CHECKPOINT_RESTORE is dropped before the app
  runs, whether or not the pid could be set, and neither `app-run.sh` nor the systemd --user manager holds one.
- L5. A re-entry joins U2, M2, P2, N, ipc, uts and cgroup of the app pid, never U1 or M1, and holds no capability
  after its exec; it runs with no_new_privs, set on the host before nsenter.
- L6. `--permissions` never enters the sandbox.
- L7. The handle of the broker and the launcher on the sandbox names the child of the outer bwrap, in a mount namespace
  other than the host one, by a pidfd checked against `bwrapinfo.json`; it can't be redirected to a host process or a
  nested one.
- L8. The broker exits when the pidfd of the sandbox turns readable, and stops restarting when it never finds one;
  subid-broker when bwrap exits, and with the app unit; what `netns-netkit up` left on the host goes with
  `netns-netkit down` or the sweep of sandbox-uplink; call units go when the unit of the broker stops.
- L9. `share` runs before the bwrap of the FHS env copies M1, or the launcher goes on without attach, which the broker
  then refuses.
- L10. No host step reads a host file into the sandbox, or writes one, through a path the sandbox can write: its home,
  its store, the binds the launcher writes. Nor does bwrap get a bind source on such a path: it follows a link at a
  source, so a bind beneath the source of a read-write bind would mount what the sandbox linked there (CVE-2024-42472
  in Flatpak). The module refuses those among the binds bwrap mounts, the home dirs the state script binds and the
  identity files the launcher writes (not modelled; `testOwnStateDir`, `testMovedState`); the mount list holds to L15.
  The launcher reads `/etc/hostname` and `/etc/machine-id` from the sources of their mounts by the link rule of L15,
  so a source a config puts where the sandbox writes gives the sandbox only what that file holds.
- L11. When the write of `app-pid.sh` to `ns_last_pid` succeeds, the app runs at `APP_PID` in P2 and keeps it, with the
  systemd --user manager there: nothing else forks between the write and the fork of the app.

`launch-ready.als`: the ready line and the tail of the output of the app reach supervise through a `journalctl
--follow` that `app-run.sh` starts in the sandbox, on the journal the sandbox sees, which holds the lines of earlier
runs. The app joins its journal stream only once the follower runs.

- L18. Without an attacker, only a ready line of the current run ends the splash, and the one the app writes does.
- L19. Nothing reaches supervise before a process of the sandbox of the current run writes it: what an earlier run
  wrote in the journal counts only through a process of this one, as the units it left in its home do.

`launch-attach.als`: the host attaches the mounts of the launcher into M2 while the child of the FHS env's bwrap waits
on a `--block-fd`, handed over as a pidfd on a host socket in M1. The list holds the mounts, devices, state binds and
files of the launcher, and subid-broker adds the cgroup of the sandbox at `/sys/fs/cgroup`; the bwraps mount `/nix`,
the store, nixpak's own and what the launcher adds for the journal and the brokers.

- L12. The app never runs without every configured mount at its destination, from its source, unhidden. The block
  read returns on EOF too, and a crashing process can't kill the child first, so the init of the FHS env exits unless
  `/` is read-only, which only the remount of the host after the last mount makes it.
- L13. The host serves one request per launch and attaches only into M2.
- L14. `/` is read-only before the app runs.
- L15. Nothing is attached but the object at the configured path, found without following a link, and only at the
  configured path: a link before the last name of a source or a mount point fails the attach, one at the last name of
  a source is attached as the link, which gives the sandbox nothing it doesn't reach already, one at the last name of
  a mount point gets the mount on top of it, and a mount point renamed by a sandbox sharing the directory fails the
  attach. Accepted: after the attach, a sandbox sharing a read-write folder can still rename or
  remove a mount point in it, which detaches that mount (README), as it could under bwrap.
- L16. A mount configured read-only stays read-only.

`launch-create.als`: a source with `missing = "create"` where every host user writes, such as the scratchpad of Claude
Desktop in the `/tmp` of the host. The attacker there is another host user, who can make the name first as a folder, a
file or a link of its own.

- L17. What the attach mounts for a create source is a folder of the user: an existing source that is anything else
  refuses the launch, and in a sticky directory nobody else can replace the folder between the check and the attach.
  Accepted: a name made first by another user keeps the launch from starting until it is gone.

### D-Bus proxy

The proxy between the clients of the sandbox and the bus, under its static rules. The attacker is every client (any
destination, serial or reply, eavesdropping match rules); peers own names, call clients and reply, asked or forged.

- D1. A call reaches its destination only when the rules let the client call it there, by the name or by the unique
  name of its owner.
- D2. A reply only answers a call let through: no two calls let through await replies on one serial, a reply reaches a
  client only for a serial awaiting one and, for a call to the bus, only from the bus, and the reply of a client
  reaches only a peer whose call to it awaits one.
- D4. No client gets a call addressed to another.
- D5. A method no rule lists reaches no one, by any name, however ownership changes. With `open-uri` or
  `notifications` off, the sandbox has no call that makes the host open a URI or show a notification. Known limit
  (`D5oneNameOnly`): a consumer rule that lists the method under another name of the same process opens it again.

### Network

The netkit pair of each launcher, both ends with policy blackhole: `peer` on the sandbox end, `primary` on the host end
for port forwarding, einat on the uplinks with `pre` ahead of it and `post` after it on tcx ingress, `egress` after it
on egress. The attacker is every sandbox (any packet, any source), every LAN host, every peer behind another host
device (a VPN, a container bridge), and the host setup, which changes at any step: the ruleset, forwarding, routes,
attached programs, einat running. Each check of a program is a guard with a revert check.

- N1. No sandbox packet reaches local delivery on the host except on a flow the host started to that sandbox under a
  grant. A flow starts only on a TCP SYN without ACK or a datagram of a connected UDP socket.
- N2. A sandbox packet leaves the host only through the einat uplink with the default route, SNATed from that sandbox
  address, never to a multicast or broadcast destination, and never into the subnet of another NIC (`GatewayOnly`).
  What the host routes into a VPN goes out through that uplink instead.
- N3. A packet from outside the host reaches a sandbox only reverse-NATed by an einat binding, on a flow that sandbox
  sent out itself.
- N4. No packet of one sandbox reaches another directly; through the LAN it is N3.
- N5. Failures only narrow: N1 to N4 and N6 hold under every change of the host setup, a ruleset flush included
  (netfilter is on no path). A detached program, an uplink without einat, an einat restart ahead of `pre` or an
  evicted flow pass nothing more.
- N6. A packet from the host reaches a sandbox only on a flow to a port granted to it.
- N7. A revoked port carries nothing more: `revoke` deletes its flows, and `peer` passes a reply only while the port is
  granted.
- N8. A sandbox sends nothing to the mDNS group but queries, and only with `permissions.network.mdns`, copied out of
  the gateway uplink from its address and port 5353: no response, announcement or probe, and no additional section,
  where mDNSResponder reads an EDNS0 Owner option as a host back from sleep and a sleep proxy then drops its records.
  Known limit: known-answer records from one sandbox can hold an answer back from the others, which share the address.
- N9. A sandbox gets mDNS from the LAN only as a response on the gateway uplink, and only with
  `permissions.network.mdns`.
- N10. A VLAN tag reaches no sandbox, and nothing of a sandbox leaves with one.
- N11. No sandbox reply reaches the host on a flow idle past its timeout (TCP an hour, UDP and after a FIN of the host 2
  minutes; only a packet of the host renews it) or one the host reset. The sandbox opens no connection to the host.
- N12. Only processes of the owner of a sandbox reach its granted ports.
- N13. A LAN packet from a sandbox address reaches nothing while `pre` is attached, the host stack included.
- N14. No sandbox packet reaches a link-local destination off the host or a known cloud metadata address, so a metadata
  service doesn't answer it with the credentials of the host: einat would NAT it to the host address.

- N15. With the uplink off, only the host exchanges packets with the sandbox through netkit. N1, N11 and N12
  constrain those packets. The model admits old NAT bindings for reused host-only addresses. `vm-launch` checks
  both address families, grant and revocation, absence from the redirect map and denied LAN and Internet access.

Known limits, not modelled:

1. einat filters endpoint-independently: once a sandbox sent out from a port, any host reaches that binding.
2. The neighbour limit of `peer` covers next hops on the subnet of the gateway uplink. With no gateway there (a default
   route on the link), each destination routed elsewhere is its own next hop, outside the limit.
3. The registration map holds 1024 entries, two a sandbox: 512 sandboxes, 32 users at the limit of 16 each.

## Not modelled

1. Kernel bugs: the models take the man pages as the behaviour of the kernel.
2. The compositor, the portals and the notification daemon beyond what the proxy lets through, and Wayland itself.
3. A compromised host user: it owns U1 and everything below it.
4. A launcher with `permissions.network.enable` off: N1-N15 say nothing about it. `vm-launch` checks it has no `eth0`,
   and with hooks the device they set up.
   What is left of making the host fetch something is outside the models or the user's to give: a granted host command
   or socket, bus rules of the consumer (the limit of D5), and the tray, whose replies D2 lets through.
5. The code of host commands and the servers of host sockets, the network beyond the uplinks, side channels, timing
   beyond the fake clock, and exhaustion of the host beyond the budgets of the broker.
6. Taking back access a holder already has: the models ask only that holders are listed (P5).
7. A host mount that aliases a denied directory or a launcher's state dir, at a ceiling root, inside a grantable folder
   or on the path of a bind source: the mount and config of the user.

## Model files and tests

`sandbox.als` is the shared base: the kernel rules of user namespaces, capabilities, setns, pid visibility and locked
mounts, with checks that test only that encoding. `protocol.als` with `protocol_events.als`, `protocol_state.als` and
`protocol_system.als` is the system the protocol checks share; `proxy.als` the one `proxy-checks.als` checks.

| properties | model file | Go tests |
|---|---|---|
| S1-S4 | `structure-attacker.als` | |
| S5, S10, S11, S14 | `structure-mounts.als` | S11: `TestAttackRootSwap`, `TestAttackDeniedLink`, `TestFolderLinkOut`, `TestFolderOnSubmount`, `TestFolderSubmount`, `TestFolderFlags`, `TestOpen`, `TestOpenMagicLink`, `TestCloneFlags`; `vm-work`: the grant of a link, of a folder with a mount inside |
| S6, S8 (and L2), S9, S12 | `structure.als` | S6, S9: `TestBrokerMachine`; S12: `TestAttackStoreSwap`, `host-execs` |
| S7, S13 | `structure-race.als` | S13: `TestPeerGoneAfterRead` |
| S15 | `journal.als` | `TestSuperviseFailureLogs`; `vm-launch`: a journal of the sandbox's own; `vm-work`: a volatile journal |
| P1, P2, P6, P7, P14 | `protocol-consent.als` | `TestBrokerMachine`, `TestLiveMachine`; P7: `TestNotificationForged` |
| P1, P6 in the window | `protocol-window.als` | |
| P3, P4, P9-P13 | `protocol-life.als` | `TestBrokerMachine`, `TestLiveMachine`; P4: `TestCallEndedBeforeStart`, `TestNoOutputAfterEnd`, `TestCallUnit`; P11: `TestInstanceGone` |
| P18 | `protocol-life.als` | `TestPortMachine` |
| P5 | `protocol-tree.als` | `TestHolders*`, `TestFolderSubmount*` |
| P16, P17 | `protocol-calls.als` | `TestBrokerMachine`, `TestLiveMachine` |
| L1 | `launch.als`, `launch-fhs.als` | |
| L4, L9 | `launch-fhs.als` | L9: `TestShareTooLate` |
| L5, L6, L7 | `launch-reentry.als` | |
| L8, L10 | `launch-host.als` | L10: `testOwnStateDir`, `testMovedState` (nix-unit), `TestReadInside`; `vm-launch`: "identity" |
| L11 | `launch-pid.als` | |
| L18, L19 | `launch-ready.als` | L19: `TestSuperviseFailureLogs`; `vm-launch`: L18 in "a journal of the sandbox's own" (a start after one that left its ready line in the kept journal waits for the app) |
| L12-L16 | `launch-attach.als` | L12: `TestHoldKillsBeforeRelease`, `TestBwrapHoldRefused`, `TestHoldAttaches`, `TestAttachOrder`, `TestAttachFailedKeepsRootWritable`, the `claude-desktop` check (ChildCheck, NoBwrapRemount); L13: `TestAuthorizeHold`, `TestHoldServedOnce`, `TestHoldRefusedUsesItUp`; L14: `TestAttachOrder`, `TestHoldAttaches`; L15: `TestOpen`, `TestOpenMakes`, `TestOpenMagicLink`, `TestAttachSourceLinks`, `TestAttachRefused`, `TestAttachOptional`, `TestAttachDestLinks`, `TestAttachOntoEtcLink`, `TestAttachRename`; L16: `TestAttachOrder`, `TestAttachReadOnlyTree`, `TestCloneFlags`; `vm-launch`: L12, L15 in "launch" (a link in the middle of a source in the home: the launch fails, the launcher says why, and no app runs; one at the last name is mounted as the link), L12, L14, L16 in "the root is read-only, the mounts on it aren't" and "the launcher's mounts land where the config says" (/tmp, /etc, rw below ro, links at sources, bind parents read-only); `vm-work`: a folder grant beside the attached mounts |
| L17 | `launch-create.als` | `TestOwnDir`, `TestBindsCreateExists`; `vm-launch`: "launch" (a folder of another user at the name of the scratchpad refuses the launch), "Claude Code's temp dir is bound from the host" |
| N1-N15 (N8 and N9 as `M1` and `M2`) | `network.als` | |
| D1, D2, D4, D5 | `proxy-checks.als` | D1, D2: `TestJudgeMachine`; D1, D2, D4: `TestProxyMachine` |

The state machines run the actions of a model as `rapid` sequences and compare the code with a reference model after
every step. `TestBrokerMachine` runs the protocol actions against the broker, and `TestLiveMachine` against the daemon
of the work launcher in `vm-live`. Their calls run to the answer in one step, and they look for instances only at
requests, answers and grants, so the tests above cover a call waiting for its slot or running across a revoke, and an
instance gone on the timer. Also outside the machines: `mature` and `forge` (`notify_test.go`), `withdraw`
(`TestCallerHangUp`, `TestMCPCancelWithdraws`), renames beneath a ceiling (`attach_test.go`, `swap_test.go`) and the end
of the sandbox. The live machine has no time passing, no instances, no other launcher, and no notification clicks or
Options: the notification server of the VM is a fake that never answers. `TestProxyMachine` runs the actions of
`proxy.als` against the proxy between a real `dbus-daemon` and clients on the wire; `TestJudgeMachine` drives the judge
of one connection without sockets, so replies and owner changes interleave in any order. Both predict the verdict on
generated messages with a model of the D-Bus specification written from it alone (`cmd/dbus-proxy/internal/spec`).
