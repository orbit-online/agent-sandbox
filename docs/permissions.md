# Permissions: granting the sandbox outside access while it runs

## Why

Everything the sandbox can reach is fixed when it starts: binds, devices, D-Bus rules, the network. Anything else
needs a config change, a rebuild and a restart, so access tends to get granted broadly and kept forever. Some access
is only needed for a task: a folder for an afternoon, a VM while it runs, a cert for an hour.

The permissions broker grants and revokes such access while the sandbox runs. The user answers each request in a
notification drawn on the host, picks how long it lasts, and sees and revokes live grants in a Permissions window.

## Goal

- One daemon per launcher, on the host, outside bwrap. It is the only place that enforces anything: what runs on the
  host for the sandbox carries no consent or grant checks of its own, so a bug there can't leak access.
- On the host, for the sandbox, run only the broker and declared host commands. A host command is a script, an
  argument schema, a description and a capability, declared in the Nix config of the sandbox. It runs only under a
  grant the user gave, with its bounding arguments fixed by the grant and its free arguments named in the consent.
- A static surface: the MCP server lists every declared host command from its start, as Claude Code ignores tools
  added later (What's verified, 8), and host sockets sit at addresses that don't change. Authorization happens at call
  or connection time.
- Everything else runs inside the sandbox, over granted primitives: a socket, a folder, a port.

What the broker guarantees: nothing runs without a grant; a grant covers exactly the values of the bounding arguments it
names; arguments stay data, which the broker validates and never interprets; and the consent says what is really
granted, free arguments included. The schema keeps a config tidy and guarantees nothing: a command may declare a free
string with no pattern, and then the grant hands that string over whole. What a script does with its input is the
config's responsibility, as with a sudoers entry. Whether a script leaves something running isn't a security property
either: a script can start a server, and the program it drives (QEMU) may be resident anyway.

## What's verified

On kernel 6.18, bubblewrap 0.12.0, Claude Code 2.1.309 (`scripts/ns-inject-spike.py` covers the first four):

1. An unprivileged host process can bind folders (rw, ro) and device nodes into a running sandbox and detach them:
   a helper joins the userns owning the target mount namespace, unshares a mount namespace of its own,
   `open_tree(OPEN_TREE_CLONE|AT_RECURSIVE)` there (plus `mount_setattr` for read-only) and passes the fd on; a
   second process joins that userns and mount namespace and `move_mount`s it. `open_tree` straight on a path from
   another mount namespace fails (EINVAL).
2. The owner of the mount namespace is found with `ioctl(NS_GET_USERNS)` on it. Without `--userns-block-fd`, bwrap
   runs the sandbox in a second userns that has no capabilities over its mounts; the sandbox passes the block fd at
   both levels, so there they coincide.
3. The sandbox can't unmount a grant. `MNT_DETACH` leaves files and cwds already open inside working.
4. With the grant directory `MS_SHARED` in M1 (the mount namespace of nixpak) before the bwrap of the FHS env copies
   it, mounts and unmounts there propagate into M2, where the app runs, and further down to anything that keeps slave
   propagation. That holds with the grant directory a read-only bind of a directory outside, the mountpoints made
   outside.
5. `SO_PEERCRED` and `SO_PEERPIDFD` give the pid of a peer as the daemon sees it (and a pidfd) from three pid
   namespaces down.
6. Claude Code sets `CLAUDE_CODE_SESSION_ID` in the environment of what it spawns (MCP servers, shells), and not in
   its own. The app starts its MCP servers itself with only `HOME`, `PATH`, `SHELL` and `USER`, so a server it starts
   finds no session above it, and a grant can't be tied to a session.
7. xdg-dbus-proxy takes its rules from its arguments only; there is no way to change them while it runs.
8. Claude Code doesn't pick up tools an MCP server adds mid-session with `notifications/tools/list_changed`, in the
   Code tab of the app or in `claude -p`, though its documentation says it would.
9. nixpak (as locked here) starts one D-Bus proxy, `dbusProxy.exe` with the argv from `dbusProxy.args` plus
   `--fd=3`, and waits for a byte on that fd (`launcher/dbus_proxy.go`). It writes that config at build time, with
   `dbusProxy.exe` a script of its own that runs `pkgs.xdg-dbus-proxy` in a bwrap with `/.flatpak-info`, because
   portals read `/proc/<caller>/root/.flatpak-info` and the caller they see is the proxy (`modules/launch.nix`).
   `dbus.args` are passed literally, without expanding variables.
10. godbus/dbus v5.2.4 decodes and encodes single wire messages with their file descriptors
    (`DecodeMessageWithFDs`, `Message.EncodeToWithFDs`), which is what a filtering proxy needs.

## Components

```
host (user, no capabilities)                       sandbox
┌──────────────────────────────┐                   ┌───────────────────────────────────────────┐
│ permissions-broker (daemon)  │  request.sock     │ /run/permissions/                         │
│  consent, leases, grants     ├──────────────────►│   request.sock     (requests, calls)      │
│  host command calls (units)  │  grant dir bind   │   <grant>/         (mounts)               │
│  socket splicing             │                   │   sockets/<cap>[/<instance>]              │
│  mount helpers               │                   │                                           │
│ control.sock (host only) ◄───┼─ Permissions      │ permissions MCP server (stdio)            │
│                              │  window           │                                           │
│ D-Bus proxy (session bus),   │                   │ session bus socket                        │
│  in the bwrap of nixpak      │                   │                                           │
└──────────────────────────────┘                   └───────────────────────────────────────────┘
```

- `permissions-broker`, in `cmd/permissions-broker/`: one per launcher, the transient user unit
  `<sandbox>-permissions.service` (`<sandbox>` is `<app>[-<launcher>]`), which the launcher starts before the
  sandbox. It listens on `request.sock` in the grant directory, for the sandbox; on one socket per declared host
  socket (Host sockets); and on `<sandbox>-permissions-control.sock` on the host, mode 0600, for the window and the
  launcher. The control socket answers only peers in the user namespace of the daemon, so nothing in the sandbox can
  use it even if a ceiling exposes the path.
- The grant directory: `$XDG_RUNTIME_DIR/agent-sandbox/<sandbox>-permissions/` on the host, bound **read-only** at
  `/run/permissions` in the sandbox. Connecting to a socket on a read-only bind works; creating, renaming or replacing
  anything in it doesn't, so the sandbox can't plant a symlink where a mountpoint or socket will go. The daemon creates
  every entry on the host side, without following links, and refuses to start when the directory isn't its own.
- `permissions-mcp`, the same binary as an MCP server in the sandbox, a client of `request.sock` (MCP).
- The D-Bus proxy in `cmd/dbus-proxy/`: the session-bus proxy nixpak starts, with static rules (D-Bus).
- The Permissions window, a Qt 6 QML app in Go, opened by the desktop action "Permissions"
  (`<sandbox> --permissions`), which the launcher handles before it looks for a running sandbox. It is a client of the control
  socket only: all state, the recent decisions included, lives in the daemon. It shows what is waiting, what is
  granted with the calls made under it, and what the configuration gives from the start (Overview). Pending requests
  keep the order they arrived in and a row doesn't move under the pointer, though the sandbox can cause a refresh at
  will. Every value the sandbox chose stands on a row of its own and is escaped where it would break a line, turn the
  text around or hide.

### Handle on the sandbox, and restarts

The daemon finds the sandbox as the launcher does (`internal/sandbox`): `bwrapinfo.json` of nixpak gives the pid of
the outer bwrap. The daemon accepts that pid only while it is in the mount and pid namespaces the file reports, its
parent is in the user namespace of the daemon, and its own user namespace is a child of that one. A stale pid, held by
now by a process in another sandbox or a nested namespace, doesn't pass. The daemon then pins the user, mount and uts
namespaces of the sandbox, and every helper joins those. Code running as the init of bwrap could move the pid into
namespaces of its own (`unshare -Um`); the daemon refuses to act once the pid shows namespaces other than the pinned
ones. When the sandbox ends, the daemon stops its units and exits.

Grants end with the daemon, a crash included: the connections it splices close, the units of host command calls are
bound to its unit (`BindsTo=`), and its `ExecStopPost=` detaches the folder grants. Credentials a host command printed
stay valid until they expire. Started again, the daemon runs the same cleanup, takes over the shared grant directory
and starts with its standing grants alone. Leases that ran while it was down are gone; the agent asks again.

### Sharing the grant directory

The bwrap of the FHS env copies M1 when it starts. Before that, the bwrap of the launcher (mode parent, inside M1)
sends `share` on `request.sock`, and the daemon makes `/run/permissions` shared in M1. Shared in M1, a grant reaches
M2 and every mount namespace nested in it, none of which the daemon has to find. The daemon serves `share` once per
sandbox: a second one would come after the copy, where grants no longer reach the app. If `share` fails, the app
starts without folder grants, and the daemon refuses folder requests (`unshared`).

### Privileged steps in a Go process

The kernel refuses to move a multithreaded process into another user namespace, so the daemon runs these steps as
helpers of its own binary under `nsenter --user`. None of them is exec'd in M1: from a nested user and mount
namespace, the sandbox can rename a directory that is a mountpoint in M1 (`/nix/store`, `/run/permissions`) and put
one of its own in its place. The helpers join M1 themselves and resolve nothing there but the grant directory, which
must be a mount root with the device and inode of the host directory, reached without links. They act on single
entries beneath it, which only the daemon creates.

## The options of a launcher

Everything that lets a launcher reach outside the sandbox is set under `permissions`, on the launcher
(`agent-sandbox.<app>` or one of its `launchers.<name>`). From the start: fixed when the sandbox starts, changed by a
rebuild, and listed in the window (Overview). On request: what the broker may grant while the sandbox runs, after
asking the user.

| Option | When | What |
|---|---|---|
| `permissions.binds.<path>` | from the start | A host path mounted at `<path>`: `src`, `rw`, `optional`, `enable`, and an app's own (Claude Desktop's `mcp`) |
| `permissions.devices.<path>` | from the start | A device node, bound where it exists on the host: `enable` |
| `permissions.bus.<name>` | from the start | What the app reaches of a well-known name on the session bus, through the proxy (D-Bus): `policy`, `call`, `broadcast`, `versions` |
| `permissions.network.enable`, `.mdns` | from the start | The network of the sandbox, and mDNS in it |
| `permissions.network.hooks.<name>` | from the start | An executable the launcher runs in the netns of the sandbox before the app starts, in the order of their names |
| `permissions.commands.<capability>` | on request | Host commands (Declared host commands) |
| `permissions.sockets.<name>` | on request | Host sockets (Host sockets) |
| `permissions.folders.<path>` | on request | A host folder the sandbox may ask for, it or one beneath it (Mounts): `rw`, `enable` |
| `permissions.grants.<name>` | on request, given at the start | A standing grant (Standing grants): `capability` (the name, unless set), `params`, `enable` |
| `permissions.broker.enable` | | Runs the broker, without which nothing is granted on request. With a network it has the `port` capability built in (Ports) |

Every entry is keyed by what it names, so `mkForce` reaches it. The one list is the rules inside a bus entry: to drop
one, turn off the feature that holds it.

### Features

A feature bundles entries of `permissions` behind a switch, with words for the user and for the agent:

```nix
features.<name> = {
  enable = false;
  # What it gives the sandbox, one line; required while it is on
  description = "...";
  # What to know before turning it on, one line; optional
  note = "...";
  # Definitions of the options above, applied while the feature is enabled
  permissions = { ... };
};
```

The body goes into the `permissions` of the launcher as one more definition while the feature is enabled. So every
check on those options holds for what a feature adds, and an entry a feature adds is overridden or turned off like any
other (`permissions.devices."/dev/kvm".enable = false` beside `features.kvm.enable`). The window and the environment
doc of the sandbox show the enabled features with description and note. Consumers add their own by name. The option
docs of `features` give the risk of each:

| Feature | Default | Gives |
|---|---|---|
| `notifications` | with the network | The `Notification` interface of the portal. A way to send data out |
| `open-uri` | with the network | The `OpenURI` interface of the portal; `xdg-open` and the links of the app go through it. A way to send data out |
| `tray` | off | The tray item of the app. A way to send data out, and closing the window hides the app |
| `kvm` | off | `/dev/kvm` |
| `gpu` | off | `/dev/dri`, the graphics drivers of the host and NVIDIA device nodes |
| `cuda` | off | `/dev/nvidia-uvm`, beside `gpu` |
| `audio` | off | The PipeWire and PulseAudio sockets and `/etc/alsa`, unmediated |
| `keep-awake` | off | `Inhibit` and `UnInhibit` of PowerManagement. The sandbox can drop the holds of other apps |
| `request-send` | off | The capabilities `request-send` and `request-send-write`, for the origins in `features.request-send.origins`. Needs the broker |

## What can be granted

A grant is of a capability, with values for its bounding arguments where it has any. Four types, each named for what
is granted:

- `command` (`permissions.commands`): host commands, scripts run on the host per call;
- `socket` (`permissions.sockets`): host sockets, each reachable at a stable address inside;
- `attach` (`permissions.folders`): a folder mounted in the namespaces of the sandbox;
- `port`, built into the broker: a port of the sandbox the host reaches.

### Declared host commands

A capability groups commands that one grant covers. It declares its bounding arguments; each command declares its free
arguments, its result type and what it runs. Descriptions are for the agent (the MCP tools); the consent texts are for
the user:

```nix
permissions.commands.windows-vm = {
  description = "Control a running Windows VM";
  consent.title = "control the Windows VM";
  bounding.vm = {
    type = "string";
    description = "the VM";
    instances = "$XDG_RUNTIME_DIR/windows-vm/*/qmp-agent.sock";
  };
  exclusive = true;
  commands = {
    screenshot = {
      description = "Take a screenshot of the VM's screen";
      consent = "Take screenshots";
      result = "image/png";
      run = [ "${windows-vm}/bin/windows-vm" "screenshot" ];
    };
    click = {
      description = "Click at a position on the screen";
      consent = "Click on the screen";
      arguments = {
        x = { type = "integer"; minimum = 0; maximum = 7679; description = "column, in pixels"; };
        y = { type = "integer"; minimum = 0; maximum = 4319; description = "row, in pixels"; };
      };
      run = [ "${windows-vm}/bin/windows-vm" "click" ];
    };
    exec = {
      description = "Run PowerShell in the guest";
      consent = "Run any PowerShell, up to system level";
      arguments.script = {
        type = "string"; multiline = true; maxLength = 65536;
        description = "any PowerShell, run as SYSTEM";
      };
      run = [ "${windows-vm}/bin/windows-vm" "exec" ];
      timeout = "PT5M";
    };
  };
};
```

- Bounding arguments belong to the capability, and a grant fixes their values: one grant of `windows-vm` with
  `vm = "win11"` covers every call of its commands on that VM and no other. A capability without bounding arguments
  is granted whole.
- Free arguments belong to the command. A grant covers any value the schema allows, for the lease of the grant.
- The schemas are a subset of JSON Schema the broker validates itself: `string` (`maxLength`, `pattern`, `enum`),
  `integer` and `number` (`minimum`, `maximum`, `enum`), `boolean`, and arrays of those (`items`, `maxItems`), each
  with its `type`. A `pattern` matches the whole value. The broker would ignore any other keyword, so the module
  refuses one. Strings carry no control
  characters unless declared `multiline` (newlines and tabs then). A string marked `opaque` is data the user has
  nothing to read in (a public key, a CSR), shown by its digest. A free string without `maxLength` may be 64 Ki
  characters. A number is one a float64 holds, in at most 800 digits and an exponent within ±400. Bounding arguments
  are scalars on one line. A call must give every free argument; a bounding argument it leaves out is a value of its
  own, except one with `instances`.
- `consent.title` completes "<agent> wants to …" in the notification ("control the Windows VM"), and the `consent` of
  each command says what it lets the agent do (Consent). Both are plain words for someone who isn't technical, without
  ranges or limits: the window shows those in its Details, from the schemas.
- `result` is `text` (the default) or an image MIME type.
- `maxValidity` caps the validity a call is told, for commands that issue credentials.
- `exclusive`: an instance may be granted to one launcher at a time. A request for an instance another launcher holds
  is refused, naming it.

The module checks at eval what it can, the daemon the rest at its start, and a config error keeps the daemon from
starting.

### Running a call

A call is `call` on `request.sock`, which the MCP server sends for the MCP tool of the command. The broker:

1. validates the arguments against the schemas, and the bounding values against the instances (below);
2. looks for a live grant of the capability with the same bounding values; without one, it asks the user with the
   `reason` and proposed `lease` of the call, and makes the grant on Allow. A `once` grant covers the call it was made
   for and no other;
3. runs the `run` of the command as a transient user unit bound to the unit of the daemon, with `RuntimeMaxSec=` its
   `timeout` (default one minute), in the environment of the user manager and nothing of the sandbox. The arguments go
   on stdin as one JSON object, never on argv and never through a shell:

   ```json
   {"capability": "windows-vm", "command": "click", "grant": "g-3f2a91",
    "bounding": {"vm": "win11"}, "arguments": {"x": 120, "y": 40}, "validity": "PT58M"}
   ```

   `validity` is the time the grant has left, capped by `maxValidity`; a lease without an end (lock, standing, once)
   gives `maxValidity`, or none when the command declares none.
4. answers with what the script printed: exit 0 gives its stdout as MCP text (UTF-8, or the call fails) or as image
   content of the declared type. A non-zero exit, a timeout or more than 16 MiB on stdout is an MCP tool error
   carrying the last 4 KiB of stderr.

One call per set of bounding values runs at a time, at most four in all, and a call waits two minutes at most for its
turn. The end of a grant stops its running calls. The window shows the last 200 calls, covered or not, with their
arguments, so a one-hour `exec` grant shows what ran under it.

### Writing a host command

The broker stops at the grant and the schema. The rest is the script's, and it runs as the user on the host. What
keeps one safe:

- Fix in the script, or in a bounding argument, everything that bounds access. Leave free only what the consent can
  say plainly: "Type any text", "Run any PowerShell".
- Read arguments from stdin with a JSON parser and pass each as one argv element of what it runs. Never `eval`,
  `sh -c` or string interpolation into a command line; put `--` before arguments that could start with `-`.
- Prefer enums and bounded integers to strings, and a fixed set of operations to a general one. Raw protocol access
  (QMP, a shell) is a capability of its own and gets a consent that says so: QMP can make QEMU open host files.
- Take no paths. If a command must, resolve them under a fixed root without following links, as the mounts of the broker
  do.
- Print only what the sandbox may see. Secrets stay on the host: a signing command reads its CA key, takes a public key
  as an opaque argument, fixes the principals and the validity, and prints the certificate.
- Exit when done. What a script leaves running is the config's to answer for.

### Instances

A bounding argument with `instances` takes only values its glob matches now: one `*` in one path segment, whose match
is the value. The broker expands the variables of its environment and a leading `~/`. For windows-vm, a VM is an
instance while its runtime directory has `qmp-agent.sock`. The broker globs at each request, call and answer, and every
30 seconds; a grant whose instance is gone ends.

### Host sockets

A declared host socket is reachable inside at a stable address while a grant covers it:

```nix
permissions.sockets.ssh-agent = {
  description = "Sign with the keys in the host's SSH agent";
  path = "$XDG_RUNTIME_DIR/ssh-agent.sock";
};
```

The broker listens at `/run/permissions/sockets/<capability>`, or `sockets/<capability>/<instance>` with a bounding
`instances` glob whose matches are the sockets. A connection without a live grant is closed at once (the MCP `request`
asks for the grant, since a connection carries no reason). With one, the broker connects to the host socket and copies
bytes both ways. It parses nothing, passes no file descriptors and checks no peer: only the sandbox and the host user
reach the address. A revoke closes the connections of the grant. An address file name, the capability or the
instance, has at most 80 bytes: the broker refuses a longer capability name, lowers the `maxLength` of the `instances`
argument to 80, and takes a longer match for no instance.

A socket that reaches no more than a host command capability already does needs no consent of its own. With
`grantedBy` naming that capability, whose bounding arguments are those of the socket by name, a grant of the commands
opens the socket for the same bounding values; the socket has no grants of its own. A request of the socket asks for
the commands, with their consent. A UI Automation socket for the VMs of `windows-vm` is one: every VM it reaches the
commands reach too, PowerShell as SYSTEM included.

```nix
permissions.sockets.windows-vm-uia = {
  description = "Use UI Automation in a running Windows VM";
  grantedBy = "windows-vm";
  bounding.vm = { type = "string"; description = "the VM"; instances = "$XDG_RUNTIME_DIR/windows-vm-uia/*.sock"; };
};
```

The host service sees the broker as its peer: an unsandboxed process with no `/.flatpak-info`, whose pid and
credentials are what `SO_PEERCRED` and polkit see. So a host socket must be one whose service authorizes nothing by
its peer, or whose peer checks the grant is meant to pass. Never declare a D-Bus bus, a portal or a service that
trusts `SO_PEERCRED`: that would hand the sandbox the standing of the host user past every rule of the D-Bus proxy. An
SSH agent fits: it authorizes by holding the socket.

The module and the daemon refuse what is known to hand over more than its own service: anything beneath `/proc`,
`/run/dbus`, `/var/run`, and in `$XDG_RUNTIME_DIR` its `bus`, `systemd/` (the private bus of the user manager: a
transient unit runs code on the host), `at-spi/`, `.dbus-proxy/`, `dbus-*`, `agent-sandbox/`, `.flatpak/` and
`nixpak-*`; the paths the D-Bus address variables name; and `$XDG_RUNTIME_DIR` itself or what holds it. A glob is
refused when its `*` could fall within one of those. The broker reaches a socket without following a link anywhere on
its path, so a link planted in the directory of a glob or swapped in for a declared socket leads nowhere. This list is
a guard against the known buses: what any other socket gives the sandbox is the config's responsibility, as with host
commands.

### Ports

The capability `port` lets the host reach one TCP or UDP port of the sandbox: `{"protocol": "tcp", "port": 8080}`.
Every launcher with the broker and `permissions.network.enable` has it. The network of the sandbox drops everything
else the host sends it, and the LAN reaches no port. Over UDP the sandbox answers only a host client with a connected
socket: a datagram from an unconnected `sendto` starts no flow, so the reply is dropped. The user can change only the
lease of a port request.

A port grant answers with the addresses the host reaches, `<IPv4>:8080` and `[<IPv6>]:8080`. When it ends, the port
closes and open connections from the host stop, unless another grant holds the port. No port outlives the daemon that
granted it.

### Mounts

The broker mounts a host folder into the namespaces of the sandbox, at `/run/permissions/<grant>`, with
`permissions.folders` as the source ceiling (below). Revoking detaches the mount.

Open files survive a revoke (What's verified, 3), and so does a copy of the mount a process in the sandbox made in a
mount namespace of its own (`unshare -Urm`, `mount --rbind`). The daemon tracks the mount of a grant by its mount id,
since the sandbox can rename `/run/permissions` in M1 and put another directory there; the detach goes through all the
same, as removing the mountpoint on the host unmounts the grant in every namespace.

After the detach, the daemon lists the processes of the sandbox that still hold the grant, within ten seconds: through
a working directory, a root, an open file or a mapping on it or on a copy, or a mount of it in another mount namespace.
The window shows them and offers to end them with `SIGKILL`. The daemon never refuses a revoke because something is in
use, and kills nothing without the user.

Finding holders is best effort. These keep an ended grant readable (and writable, for a read-write one) for as long
as the sandbox likes, and the window lists nobody to end:

- a file descriptor in flight in an `SCM_RIGHTS` message queued on a socket nobody reads yet, or registered with an
  io_uring as a fixed file;
- a detached mount no process has a file open on: an `open_tree` clone or a lazily unmounted copy, attached again in a
  mount namespace no process is in, or a mount propagated into a nested mount namespace that then made it private;
- a mapping whose path the daemon can't look up beneath the grant: through a detached clone of a directory beneath it,
  of a file renamed out of the grant through another mount, of a file deleted with its directory, or beneath a
  directory the user can't search;
- a process started after the scan began, which a process handing on an open file and exiting can arrange;
- whatever the scan didn't reach in its ten seconds, as the sandbox picks how many threads, files and mounts there are.

That limit comes from Linux itself. An open file description keeps its file and the mount it was opened on alive,
whatever happens to the mount after, and Linux has no general `revoke()` that cuts off descriptors already open. Only
mediating every access, with a FUSE layer in front of each grant, could cut access off at revoke, at a cost in speed
and machinery this design doesn't pay. Only ending the sandbox ends every access to a grant for sure.

#### Source ceiling and resolving paths

The sandbox has rw binds of its own, which may lie under a ceiling root, and there it can plant links that point
anywhere on the host, including at what only the daemon, with the rights of the host user, can read. So a path check
followed by a mount of the path isn't enough. The daemon checks the path lexically first: it refuses a path at,
beneath or above a denied directory, and what no ceiling source covers. A source may hold one `*`, which stands for
any part of one name (a leading dot only where the source has one, as in the shell); the ceiling root is then the part
of the path the source matches. The longest root decides whether rw is allowed. Then the clone helper:

- opens the ceiling root without following any link: a root swapped for a link to elsewhere fails;
- opens the requested path beneath it without following links or crossing mounts;
- clones that one mount without its submounts, so a source with mounts beneath it fails instead of bringing them along
  unchecked;
- mounts it read-only if asked, and a directory `nodev` and `nosuid`; a file or device node keeps the flags of the
  mount it comes from.

With no link followed and no mount crossed beneath the root, the path checked is the path cloned, so the denied
list holds on the path alone. A ceiling root on a host mount that aliases a denied directory (a ceiling on
`/mnt/home` where that is a bind of `/home`) gets around it: that is the mount and ceiling of the user, and their
responsibility.

The path shown to the user is the one resolved, read back from the fd. A grant is of the path: what is mounted is
whatever is at the path at mount time, within the ceiling and outside the denied list. Between the question and the
mount the sandbox can only rename within its own rw binds, so a directory it swaps into the path is one it could read
and write already. A folder stays mounted when the sandbox renames it out of the matches of a glob.

Never grantable, whatever a ceiling says: the state directory of every launcher (the home and store of another
sandbox) and `$XDG_RUNTIME_DIR` (the control sockets and every grant directory). A grant there would let the sandbox
approve its own requests. A ceiling over `$HOME` or `~/.config`, rw, would hand the sandbox code execution on the host
(user units, autostart): that is the choice of the ceiling, and one to avoid.

### D-Bus

The D-Bus proxy replaces xdg-dbus-proxy as the session-bus proxy nixpak starts. Like it, the proxy parses what the
sandbox sends on the host, inside a bwrap, by rules fixed at its start. The module passes nixpak a `pkgs` whose
`xdg-dbus-proxy` is this proxy, so the launcher of nixpak still starts it in the wrapper that carries `/.flatpak-info`
and waits on `--fd=3` (What's verified, 9).

The proxy takes its rules from `--config=<file>`, which the module writes from `permissions.bus`; the `dbus.policies`
and `dbus.rules` of nixpak stay empty (the module asserts it). The config is an object of well-known names:

```json
{
  "org.freedesktop.portal.Desktop": {
    "call": ["org.freedesktop.portal.OpenURI.OpenURI@/org/freedesktop/portal/desktop"],
    "versions": { "org.freedesktop.portal.FileChooser@/org/freedesktop/portal/desktop": 1 }
  },
  "org.freedesktop.StatusNotifierItem-100-1": { "policy": "own" }
}
```

Each name has a `policy` (`see`, `talk` or `own`, as in xdg-dbus-proxy), `call` and `broadcast` rules, `versions`, or
more of them. A rule is `[METHOD][@PATH]`, not empty: METHOD `*`, `IFACE.*` or `IFACE.MEMBER` (split at the last dot,
as xdg-dbus-proxy does), PATH an object path, one ending in `/*` for it and its subtree, or `/*` for any. `versions`
maps `IFACE@PATH`, an interface and an exact object path, to a uint32: the proxy answers a `Properties.Get` of the
`version` of IFACE at PATH with that number itself, and the call never reaches the owner. A version makes its name
visible as a rule does. Chromium reads Settings with any FileChooser version but 0 and uses the portal chooser from 3,
so the module answers 1: the app opens its own GTK chooser, and the FileChooser of the portal stays refused. The proxy
refuses to start on any other config: a name that isn't well-known or is the bus driver, a key twice, an unknown
field, a null, more than 64 KiB, 64 names or 64 rules in a list. The module checks the names, the rule syntax and the
caps at eval.

The proxy refuses what would let a client read traffic not addressed to it: `BecomeMonitor`, and match rules with
`eavesdrop=true`. Each message it refuses is logged as a warning (`msg=Refused`), each kind of refusal the first time
and at its 10th, 100th and so on.

The rules are all there is: there are no D-Bus grants, and the sandbox has no system bus. What a name in
`permissions.bus` gives the sandbox is the config's to judge, as with host sockets. Some names hand over the standing of
the host user: `org.freedesktop.systemd1` (transient units), `org.freedesktop.Flatpak` and
`org.freedesktop.portal.Flatpak` (`HostCommand`, `Spawn`), `org.freedesktop.Notifications` (the consent of the broker),
`ca.desrt.dconf` (the command of a keybinding), `org.gnome.Shell` (`Eval`), `org.kde.KWin` (`loadScript`) and the secret
services. The RemoteDesktop and ScreenCast sessions of the portal persist: a restore token resumes one without a
dialog. `own` of a name a host program uses makes host programs send the sandbox what they mean for that service.

Where the proxy differs from xdg-dbus-proxy 0.1.9, the version the locked nixpkgs ships, read from its source:

- It terminates SASL on both sides (EXTERNAL only, for the uid of the proxy) and forwards each message re-encoded
  from the header fields it checked. Bodies are decoded only where the proxy looks into them (bus driver calls up to
  4 KiB, NameOwnerChanged, the replies of the bus to calls it filters).
- A serial reused while its call awaits a reply ends the connection, a second Hello is refused, and a reply to a call
  to the bus counts only from the bus, so the reply to one call can't be judged as that of another. A method call
  without a destination is refused.
- A message is read only when the D-Bus specification takes its header. SASL lines are at most 16 KiB.
- `--filter` is required. Monitoring and eavesdropping are refused whatever the rules, and an `AddMatch` without an
  interface counts as eavesdropping.
- Names in the config are exact: the `.*` wildcards of xdg-dbus-proxy are refused. After `Hello` the next message of
  the client waits until the proxy knows the owners of the names the rules mention.
- Messages are at most 4 MiB (the largest of the sandbox are icons). Bytes and file descriptors count against the
  share of each client and a budget for the whole proxy (128 MiB, half the soft `RLIMIT_NOFILE`); a client that would
  go over is disconnected.

Broadcasts pass as in xdg-dbus-proxy 0.1.9: all of a name whose own policy is talk or own, and otherwise only those a
broadcast rule matches; a call rule passes none. Up to 0.1.7 any rule gave its name TALK and with it all of its
broadcasts (CVE-2026-93676). 0.1.9 also took up two checks the proxy had from the start (CVE-2026-94422): a reply is
a reply by its type, and the reply of a client goes only to the caller waiting for it.

## Requests

`request.sock` takes one JSON request per connection and answers with one JSON object.

| op        | parameters                                          | answer                                         |
|-----------|-----------------------------------------------------|------------------------------------------------|
| `list`    |                                                     | capabilities and instances, with live grants   |
| `request` | `capability`, `params`, `reason`, `lease`           | the grant: its id, and a mount or socket path or the addresses of a port |
| `call`    | `capability`, `command`, `params`, `arguments`, `reason`, `lease` | the output of the command         |
| `release` | `grant`                                             | ends the grant                                 |
| `status`  |                                                     | the live grants                                |
| `watch`   |                                                     | a stream of grant events, one JSON per line, the first `watching` once it follows them |
| `share`   |                                                     | (from the bwrap of the launcher only, see above) |

`request` grants ahead of use: a folder, a host socket, a port, or a host command capability before its first call
(`params` holds the bounding values). `call` asks only when no grant covers it.

A refused `request`, `call` or `release` (and `revoke` of the window on the control socket) answers with `error`, a
message for people, and `refused`, its category, for clients and tests to go by:

| `refused`  | why                                                                                                   |
|------------|-------------------------------------------------------------------------------------------------------|
| `unknown`  | no such capability, a call of one that isn't host commands, or no such command                         |
| `params`   | the bounding values: not an object, a key not declared, a value against its schema, one of a port missing; or those of a host command or port grant changed in the window |
| `arguments`| the free arguments of a call: not an object, one missing or not declared, a value against its schema   |
| `reason`   | no reason left once whitespace and control characters are folded                                       |
| `lease`    | none of `lock`, a positive duration, or `once` for a call; or `lock` while the lock isn't watched      |
| `unshared` | folders before the grant directory of the sandbox was shared                                           |
| `ceiling`  | a folder no ceiling source covers, one it allows read-only only, or a denied one                       |
| `instance` | no instance with these bounding values                                                                 |
| `held`     | an exclusive instance another launcher holds                                                           |
| `asking`   | the user hasn't answered the last request for the capability with these parameters, or 4 open ones of the capability |
| `blocked`  | three refusals in a row: no requests for the capability for a while                                    |
| `denied`   | the user said no: Deny, a click on the body of the notification, or a button the daemon didn't make    |
| `unanswered` | no answer in time, or the notification closed without one                                            |
| `failed`   | making the grant live failed: a mount, an address                                                      |
| `nogrant`  | a release or revoke of a grant there isn't                                                             |
| `gone`     | the caller ended, or hung up, before it was answered                                                   |

Other errors (an unknown op, a peer refused by the socket) carry no `refused`.

`reason` is required and goes into the notification as text: whitespace and control characters folded to single
spaces, at most 300 characters, quoted, markup escaped. Parameter values are quoted in the summary, a string value at
most 200 characters without control characters, so neither can pass itself off as more of the notification. An opaque
value may be up to 8192 characters, and shows as `sha256:<16 hex digits> (<n> characters)`. A free argument of a call
is never in the summary: the consent covers the values the schema allows, and the window shows the values of the
asking call whole. `lease` is the proposal of the caller: `lock` or `PT<n>H` (`PT<n>M` too), and `once` for a call.
Without one a request or call proposes `PT1H`.

What the sandbox can make the daemon spend is bounded: 64 connections per socket, so a full `request.sock` leaves the
control socket to the window; 10 seconds and 1 MiB to send a request; the call limits of Running a call.

A grant belongs to the sandbox. Every process in the sandbox runs as the same user in the same namespaces, so nothing
could keep one agent session from the grant of another: a folder is mounted in the mount namespace everyone shares, a
host socket sits in the grant directory everyone sees, and the MCP server of every session offers every tool. A
request or call a live grant covers is answered without asking, from anywhere in the sandbox, and anything in the
sandbox may release any grant. The sandbox is one trust domain toward the broker.

### Consent

The daemon asks with a notification on the host (`org.freedesktop.Notifications` on the session bus). The daemon
builds its summary from the validated, resolved request (`<agent> asks for a folder from the host (path="/srv/notes",
ro=false): "/srv/notes", read-write`), and the reason
follows below it, quoted and marked as coming from the agent. The agent is named by the app ("Claude", "Paseo"). The reason
never stands in for what is granted. Buttons: Allow (with the proposed lease, "Allow for 1 h"), Deny, and Options,
which opens the window on the request to pick another lease or, for a folder, narrow it. A click on the body denies,
as closing the notification does; on cosmic-notifications, which draws no buttons, it opens the window instead.

A grant of a host command capability covers all its commands, and the consent says so in the words the declaration
has for the user. The summary is `consent.title` and the lease, without the bounding values, as a server may cut it:
`<agent> wants to control the Windows VM for 10 min`. The body starts with what a grant covers, before the reason: the
bounding values and the lease, then the `consent` phrases of the commands, those with an
unrestricted free argument first, each marked ⚠ (`On "windows-vm" for 10 min: ⚠ Run any PowerShell, up to system
level; ⚠ Use the keyboard and type any text; Click on the screen; Take screenshots`). Whether a command is
unrestricted the broker derives from its schemas (a free string with no enum or pattern), never from the phrase.
Values are quoted with Go's `strconv.Quote`, so a line separator, a bidi control or a zero-width space can't start a
line of its own (a fake "for this call only"), turn the text around or hide a character. The window shows the same,
with a collapsed Details of every argument as its schema allows it.

A look-alike notification from the sandbox grants nothing: its buttons reach only the sandbox. Against one timed under
the pointer, the daemon and the window ignore a click within a second of a consent appearing or moving. The sandbox
can't replace or close a consent notification, and a button the daemon didn't make is a deny.

Limits on asking:

- No answer in 2 minutes denies. Once the user clicks Options, the window owns the request, for 10 minutes at most.
- One open request per capability and parameters, and at most 4 per capability, each answer applying to its request
  alone. Three refusals in a row of a capability stop requests for it for 2 minutes.
- A caller that hangs up while the user is asked withdraws its request, and the same request asks again at once. The
  MCP server hangs up when its client cancels the tool call.

Each question and how it ended go to the journal of the host side; the reason of the agent never does.

A live grant answers later requests with exactly the same parameters without asking, as does a standing grant; a host
command grant answers every call of its capability with the same bounding values. A read-only grant never covers a
read-write request, and a folder never covers its subfolders or parent.

The consent UI is only ever drawn on the host. Nothing the sandbox sends is shown other than as plain text.

## Leases and triggers

| lease      | ends when                                                                                   |
|------------|---------------------------------------------------------------------------------------------|
| `once`     | the call or request it was given for is answered; host commands only                         |
| `lock`     | the graphical session locks, or the machine goes to sleep                                    |
| duration   | the time runs out; the window can extend it                                                 |
| `standing` | revoked in the window or released from inside; back when the daemon starts again; only from the config |

Every grant also ends on revoke in the window, on release from inside, when its instance goes away, and with the
sandbox. What a host command printed under it stays with the sandbox: a certificate is valid for the validity the
command was told, whenever the grant ends, so a command issuing credentials should keep `maxValidity` short.

The MCP server asks the agent, in its tool results and at most every 10 minutes, to release grants older than 15
minutes it no longer needs. It goes by age, since the daemon can't tell whether a folder or a host socket is in use.

## Standing grants

The `permissions.grants` of a launcher hold grants the daemon makes whenever it starts, without asking: a capability and
the values of its bounding arguments, of host commands, host sockets and ports (`permissions.grants.dev-server = {
capability = "port"; params = { protocol = "tcp"; port = 3000; }; }`). Folders get none: what should always be there
is a bind, and the module asserts it. What stays granted is declared in Nix, reviewed with the rest of the config, and
taken away by a rebuild. One click in a dialog the sandbox brought up never widens access for good.

A standing grant whose instance isn't there (a VM not running yet) or another launcher holds is left out with a
warning, and a later request or call with exactly its bounding values gets it without asking. Revoke in the window, or
a release, ends a standing grant until the daemon starts again; meanwhile requests ask the user like any other.

## MCP

`permissions-mcp` is an MCP server in the defaults of the module when the broker is enabled. Its tools are fixed when
it starts, from the declarations the module writes into the store, so it lists them before the daemon answers. The
tools:

- `list`: what can be granted, with instances, and what is granted.
- `request(capability, params, reason, lease)`: blocks until the user answers, 2 minutes at most (10 with the window
  open). Returns the grant, with the mount path for a folder, the socket path for a host socket and the addresses the
  host reaches for a port.
- `release(grant)`, `status`.
- `<capability>_<command>` for every declared host command, taking the bounding arguments of the capability, the free
  ones of the command, `reason` and `lease`. A call blocks like `request` when it has to ask.

Claude Code defers MCP tools behind its tool search, so a declared command costs a tool name until it is used.

## Overview

The Configuration tab of the window shows what the sandbox reaches without asking, so the user sees the whole of its
access in one place: the binds, the enabled features, the devices, the D-Bus rules, the network, and a few lines on
what the module adds (the Wayland socket, the Nix store, `/tmp`, `/run/permissions`). An optional bind or a device
missing in the sandbox shows as missing. Nothing in it can be changed from the window: a config change and a rebuild
change it.

## Threat model

`models/README.md`: the principals, crossings and attacker of the sandbox and the broker, and the properties the Alloy
models and the property tests check.
