# Sandbox permissions

Use a mount for a project the sandbox needs every time it starts. For occasional access, enable
the broker and declare which folders the agent may request. Add these settings to the launcher.

```nix
permissions.broker.enable = true;
permissions.folders."/srv/projects".rw = false;
```

The agent can now request read-only access to `/srv/projects` or a directory below it. Approve
the request on the host and choose a duration. The agent receives a path under `/run/permissions`.
Open **Permissions** to review or revoke access. Revoking a mount detaches it, but a process
can keep using files it already opened. See [Mounts](#mounts) for the limits of revocation.

The broker can also grant access to [host commands](#declared-host-commands),
[host sockets](#host-sockets) and [ports](#ports). For access that the broker should grant
automatically on startup, configure a [standing grant](#standing-grants).

## How the broker checks access

Each launcher has a broker on the host. A tool can appear in the agent's tool list before
the user grants access. The broker checks a command on each call and a socket on each connection.
This lets clients that cache their tool list use new grants without restarting.

A command grant fixes the **bounding arguments**, such as which VM to control. The agent chooses
the **free arguments**, such as what text to type, on each call. The approval prompt describes
that freedom. The broker validates arguments against the schema and passes them to the host script
as data. The script runs as the host user and must enforce any further restrictions.
See [Writing a host command](#writing-a-host-command).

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

- **Host daemon.** The launcher starts `<sandbox>-permissions.service` before the app.
  Here `<sandbox>` means `<app>[-<launcher>]`. The daemon listens on `request.sock`, the declared
  host sockets and a private control socket, `<sandbox>-permissions-control.sock` (mode 0600).
  Only peers in the daemon's user namespace can use the control socket.
- **Grant directory.** The host binds `$XDG_RUNTIME_DIR/agent-sandbox/<sandbox>-permissions/`
  read-only at `/run/permissions`. Sandbox processes can connect to sockets there but cannot
  replace them or plant symlinks. The daemon checks directory ownership at startup and creates
  entries on the host without following links.
- **MCP server.** `permissions-broker mcp` runs inside the sandbox and talks to `request.sock`.
- **D-Bus proxy.** nixpak starts [the proxy](../cmd/dbus-proxy/) with fixed [session bus rules](#d-bus).
- **Permissions window.** Open the desktop action or run `<sandbox> --permissions`. This Qt 6 QML
  client uses only the control socket. The daemon owns the request queue, grants, call history
  and recent decisions. Pending requests stay in arrival order so a refresh cannot move a row
  under the pointer. Each sandbox-supplied value gets its own row. The window escapes characters
  that could hide, reorder or split text.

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

Set these options on `agent-sandbox.<app>` or `agent-sandbox.<app>.launchers.<name>`.

| Fixed at launch | Access |
|---|---|
| `permissions.mounts.<path>` | [Bind, tmpfs or sysfs](../README.md#mounts) at the given destination |
| `permissions.devices.<path>` | A host device at the same path, if present |
| `permissions.bus.<name>` | [Session bus rules](#d-bus) for a well-known name |
| `permissions.network` | [Network](../README.md#network), uplink and mDNS settings |
| `permissions.network.hooks.<name>` | Executable run in the sandbox network namespace before the app, in name order |

| Broker option | Access |
|---|---|
| `permissions.broker.enable` | Enables requests and, with netkit, [port grants](#ports) |
| `permissions.commands.<capability>` | [Commands](#declared-host-commands) that run on the host |
| `permissions.sockets.<name>` | [Host sockets](#host-sockets) available through the broker |
| `permissions.folders.<path>` | [Folder](#mounts) and descendants the agent may request, with `rw` as the upper limit |
| `permissions.grants.<name>` | [Standing grant](#standing-grants) applied at broker startup |

Override individual entries by key with `lib.mkForce`. Bus rules within an entry form a list.
To drop a rule supplied by a feature, disable that feature.

### Features

Group related permissions under one switch. This example defines an optional device.

```nix
features.virtualization = {
  enable = false;
  description = "Run virtual machines with hardware acceleration";
  note = "Exposes the host KVM driver";
  permissions.devices."/dev/kvm" = { };
};
```

An enabled feature needs a one-line description and accepts an optional one-line note.
Both appear in the Permissions window and the sandbox environment guide.
The module merges and checks feature permissions with the launcher's own settings.
For example, `permissions.devices."/dev/kvm".enable = false` can disable the device even
when the feature is enabled. See [built-in features](../README.md#features).

## What can be granted

A grant covers one capability and a specific set of bounding arguments, if any.
The broker supports four kinds of access. Use `command` to run a host script, `socket` to
connect to a host service, `attach` to mount a folder and `port` to let the host connect
to a sandbox service.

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

A grant for `vm = "win11"` covers **every command** in `windows-vm` on that VM.
For example, approving a screenshot also allows PowerShell for the rest of the lease.
Put commands in separate capabilities if you want to approve them independently.

Use `consent.title` to complete “<agent> wants to …” and each command's `consent` to describe
the action in plain language. The Permissions window shows schema limits under **Details**.
Set `exclusive = true` to restrict each instance to one launcher at a time.
If another launcher holds it, the refusal names that launcher.

#### Argument schemas

Every argument needs a `type`. The module rejects unknown keywords because the broker would
otherwise ignore them. The daemon checks the remaining constraints at startup.

| Type | Constraints |
|---|---|
| `string` | `maxLength`, `enum`, `pattern` (matches the whole string) |
| `integer`, `number` | `minimum`, `maximum`, `enum` |
| `boolean` | Either Boolean value |
| `array` | `items` of a scalar type above, `maxItems` |

Bounding arguments must be single-line scalars. Omitting one counts as a distinct value unless
it uses `instances`, in which case it is required. With no bounding arguments, a grant covers
the whole capability. Every call must supply all free arguments.

Strings exclude control characters. Set `multiline` to allow tabs and newlines.
A free string defaults to a limit of 65,536 characters. Use `opaque` for data such as a
public key or certificate signing request that the user should identify by digest.
Numbers must fit a float64, with at most 800 digits and an exponent between −400 and 400.

### Running a call

The MCP server sends `call` on `request.sock`. The broker validates arguments and instances,
then looks for a grant with matching bounding values. If none exists, the broker asks the user.
A `once` approval covers only the current call.

Each call runs in a transient systemd user unit tied to the daemon. The command inherits the
user manager's environment. Its `timeout` sets `RuntimeMaxSec` and defaults to one minute.
The broker sends one JSON object on stdin without shell expansion or command-line arguments.

```json
{"capability": "windows-vm", "command": "click", "grant": "g-3f2a91",
 "bounding": {"vm": "win11"}, "arguments": {"x": 120, "y": 40}, "validity": "PT58M"}
```

`validity` gives the remaining lease time, capped by the command's `maxValidity`.
For `lock`, `standing` and `once`, it gives `maxValidity` if configured and is absent otherwise.

On exit 0, stdout supplies the MCP result. Set `result` to `text` (the default, requires UTF-8)
or an image MIME type. A nonzero exit, timeout or more than 16 MiB on stdout yields an MCP
tool error with the last 4 KiB of stderr.

The broker runs one call per set of bounding values at a time, up to four calls overall.
A call can wait up to two minutes for a slot. Ending a grant stops its running calls.
The Permissions window shows the last 200 calls and their arguments, including refused calls.

### Writing a host command

Treat a host command like a sudoers entry. Review what the script can do with **any** input
that passes the schema, including what it can leave running.

- Fix the scope of access in the script or in bounding arguments. Describe free arguments
  plainly in the prompt, for example “Type any text” or “Run any PowerShell”.
- Parse JSON from stdin. Pass each value as a separate argument, using `--` before values
  that could be mistaken for options. Avoid `eval`, `sh -c` and interpolated command lines.
- Prefer enums, bounded integers and specific operations. Give raw protocol access its own
  capability and consent text. For example, QMP can make QEMU open host files.
- Avoid accepting paths. If necessary, resolve them under a fixed root without following links.
- Return only data the sandbox may see. A signing command can keep its CA key on the host,
  accept a public key, fix the principals and validity period, and return only the certificate.
- Exit when the operation finishes. Review the lifetime of any process the script starts.

### Instances

Use `instances` to restrict a bounding argument to currently available resources.
The glob contains one `*` in a single path segment. The matching text supplies the argument value.
The broker expands its environment variables and a leading `~/`. In the Windows VM example,
a VM qualifies while its runtime directory contains `qmp-agent.sock`.

The broker checks the glob on each request, call and answer, and every 30 seconds.
When an instance disappears, its grant ends.

### Host sockets

**The host service sees the broker as its peer.** `SO_PEERCRED` and polkit see an unsandboxed
user process. Never expose a D-Bus bus, a portal or a service that trusts those credentials.
That would bypass the session bus proxy. Review everything the service allows a socket holder
to do before declaring it. For example, access to an SSH agent allows signing with its keys.

```nix
permissions.sockets.ssh-agent = {
  description = "Sign with the keys in the host's SSH agent";
  path = "$XDG_RUNTIME_DIR/ssh-agent.sock";
};
```

Request a grant before connecting. The broker closes unauthorized connections immediately.
It relays bytes in both directions without parsing them or forwarding file descriptors.
Only the sandbox and host user can reach the address. The broker performs no further peer check.
Revoking the grant closes its connections.

| Configuration | Socket inside the sandbox |
|---|---|
| Fixed `path` | `/run/permissions/sockets/<capability>` |
| `instances` glob matching sockets | `/run/permissions/sockets/<capability>/<instance>` |

Each name must fit in 80 bytes. The broker rejects longer capability names, caps `maxLength`
for the instance argument at 80 and ignores oversized matches.

Use `grantedBy` only if a command capability already gives at least as much access as the socket.
The bounding argument names must match. Requesting the socket asks for the command capability,
using its consent text. The socket opens for matching bounding values and has no separate grant.
In this example, `windows-vm` already allows PowerShell as SYSTEM on the same VM.

```nix
permissions.sockets.windows-vm-uia = {
  description = "Use UI Automation in a running Windows VM";
  grantedBy = "windows-vm";
  bounding.vm = { type = "string"; description = "the VM"; instances = "$XDG_RUNTIME_DIR/windows-vm-uia/*.sock"; };
};
```

The module and daemon reject paths and globs that could expose known host buses or runtime state.

- `/proc`, `/run/dbus`, `/var/run` and their descendants
- Paths named by D-Bus address variables
- `$XDG_RUNTIME_DIR` and its ancestors
- Within that directory, `bus`, `systemd/`, `at-spi/`, `.dbus-proxy/`, `dbus-*`, `agent-sandbox/`,
  `.flatpak/` and `nixpak-*`

The broker follows no symlinks on the way to a socket. These checks cover known paths only.
For example, a user manager's private bus at another address could still allow a client to
start a transient unit on the host.

### Ports

Request `port` with a protocol and port number, for example `{"protocol": "tcp", "port": 8080}`.
The broker returns the IPv4 and IPv6 addresses the host user can connect to, such as
`<IPv4>:8080` and `[<IPv6>]:8080`. The user can change only the lease.

Port grants require `permissions.network.enable` and the broker. They work without an uplink
and do not open the port to the LAN. For UDP, connect the client socket first. An unconnected
`sendto` creates no flow for the reply, so the sandbox drops it.

When the last grant for a port ends, existing host connections stop and the port closes.
No port grant survives a broker restart.

### Mounts

A folder grant mounts the requested host directory and its submounts under
`/run/permissions/<grant>`. Configure the allowed roots with `permissions.folders`.

**Revocation detaches the mount. It cannot invalidate open files.** A process can also keep
a copy of the mount in a private namespace. The daemon tracks mount IDs so renaming
`/run/permissions` in M1 cannot redirect cleanup. Removing the host mount point detaches
the propagated mounts.

After detaching, the daemon spends up to ten seconds looking for processes that still hold
a working directory, root, open file, mapping or mount from the grant. The Permissions window
offers to terminate those processes with `SIGKILL`. Only the user can authorize that step.

An empty list does not guarantee that access has ended. The scan can miss any of the following.

- a file descriptor in flight in an `SCM_RIGHTS` message queued on a socket nobody reads yet, or registered with an
  io_uring as a fixed file;
- a detached mount no process has a file open on: an `open_tree` clone or a lazily unmounted copy, attached again in a
  mount namespace no process is in, or a mount propagated into a nested mount namespace that then made it private;
- a mapping whose path the daemon can't look up beneath the grant: through a detached clone of a directory beneath it,
  of a file renamed out of the grant through another mount, of a file deleted with its directory, or beneath a
  directory the user can't search;
- a process started after the scan began, which a process handing on an open file and exiting can arrange;
- whatever the scan didn't reach in its ten seconds, as the sandbox picks how many threads, files and mounts there are.

Linux keeps an open file and its mount alive as long as a process holds the open file description.
There is no general `revoke()` for those descriptors. Stop the sandbox to end all remaining access.

#### Source ceiling and resolving paths

A **ceiling** is the set of paths the broker may grant. Each entry in `permissions.folders`
covers a root and its descendants. Use one `*` to match part or all of a single path component.
A leading dot must appear explicitly in the pattern. The longest matching root determines
whether the user can grant write access.

**Avoid writable access to the whole home or `~/.config`.** The sandbox could install host
user units or autostart entries. Check submounts too. A host bind mount can expose a forbidden
directory under an allowed path because the broker checks paths.

The following paths are excluded from both grants and launcher binds.

- `$XDG_DATA_HOME/agent-sandbox`, its ancestors and all state beneath it except the current
  launcher's own state directory and its contents
- `$XDG_RUNTIME_DIR`, its ancestors and the `.flatpak` and `agent-sandbox` subtrees that hold
  sandbox identities, control sockets and grant directories
- `/proc`, `/var/run` and their descendants

The broker checks the path against these exclusions and the configured roots. A writable bind
could contain a symlink planted by the sandbox, so the mount helper opens each component from
`/` without following links. The launcher applies the same rules to its attached mounts.

1. Every intermediate component must be a directory. An error names the first symlink encountered.
2. The final component can be a directory, file, device node or symlink. A symlink resolves inside
   the sandbox after mounting. The helper rejects procfs links because they refer to process objects.
3. The helper clones the entire tree, including submounts. All mounts use `nosuid`, and all except
   device nodes use `nodev`. A read-only grant applies to the whole tree.

The prompt shows the path read back from the open descriptor. Approval covers what occupies that
path at mount time. Between approval and mounting, the sandbox can swap directories only within
its existing writable binds. Once mounted, a directory stays accessible even if renamed so that
it no longer matches a glob.

### D-Bus

Set session bus rules under `permissions.bus`. The rules are fixed at startup.
The broker cannot grant D-Bus access, and the sandbox has no system bus.

nixpak starts the sandbox proxy in place of xdg-dbus-proxy. It still uses a separate bubblewrap
wrapper with `/.flatpak-info` and waits for readiness on `--fd=3`. Leave nixpak's `dbus.policies`
and `dbus.rules` empty. The module generates a JSON file for `--config` keyed by well-known name.

```json
{
  "org.freedesktop.portal.Desktop": {
    "call": ["org.freedesktop.portal.OpenURI.OpenURI@/org/freedesktop/portal/desktop"],
    "versions": { "org.freedesktop.portal.FileChooser@/org/freedesktop/portal/desktop": 1 }
  },
  "org.freedesktop.StatusNotifierItem-100-1": { "policy": "own" }
}
```

Each entry can combine the following fields.

| Field | Meaning |
|---|---|
| `policy` | `see`, `talk` or `own`, as in xdg-dbus-proxy |
| `call`, `broadcast` | Lists of method or signal rules |
| `versions` | Maps an exact `IFACE@PATH` to an unsigned 32-bit version number |

Write a rule as `[METHOD][@PATH]` with at least one part present. Use `*`, `IFACE.*` or
`IFACE.MEMBER` for the method. A path matches exactly unless it ends in `/*`, which includes
the path and its subtree. Use `/*` alone for any path.

A version entry makes the name visible. The proxy answers `Properties.Get` for that interface's
`version` without forwarding the call. Chromium reads Settings for any nonzero FileChooser
version and uses the portal chooser from version 3. Returning 1 lets it use Settings while
keeping the GTK chooser and denying access to the portal chooser.

The proxy accepts up to 64 KiB of configuration, 64 names and 64 rules per list. It rejects
the bus driver name, invalid names, duplicate keys, unknown fields and nulls. The module checks
names, rule syntax and size limits at evaluation. The proxy always rejects `BecomeMonitor` and
`eavesdrop=true`. It logs each kind of refusal as `msg=Refused` on occurrences 1, 10, 100 and so on.

Review what each service can do as the host user. These permissions deserve special care.

- `org.freedesktop.systemd1` can start transient units. `org.freedesktop.Flatpak` and `org.freedesktop.portal.Flatpak` expose `HostCommand` and `Spawn`.
- `org.freedesktop.Notifications` handles consent prompts. Secret services hold credentials.
- `ca.desrt.dconf` can change keybinding commands. `org.gnome.Shell` exposes `Eval` and `org.kde.KWin` exposes `loadScript`.
- RemoteDesktop and ScreenCast restore tokens can resume portal sessions without a new dialog.
- Granting `own` can redirect messages meant for a host service to the sandbox.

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

**All sessions in a sandbox share grants.** Any sandbox process can use or release a grant,
including one approved for another agent. A grant matches the exact bounding values.
A read-only grant cannot satisfy a write request. A folder grant does not authorize a separate
mount of a parent or child directory.

Send one JSON request per connection to `request.sock`. The broker returns one JSON object
except for `watch`, which streams events.

| `op` | Parameters | Result |
|---|---|---|
| `list` | | Capabilities, instances and live grants |
| `request` | `capability`, `params`, `reason`, `lease`, optional `async` | Grant or, with `async` and enrollment, a ticket for the desktop prompt |
| `totp` | | Whether the host has enabled and enrolled TOTP |
| `wait` | `pending` (ticket ID) | Result of the same request |
| `approve` | `pending` (ticket ID), `code` (string) | Result if the code wins |
| `call` | `capability`, `command`, `params`, `arguments`, `reason`, `lease` | Command output |
| `release` | `grant` | Ends the grant |
| `status` | | Live grants |
| `watch` | | One JSON object per line, starting with `watching` |
| `share` | | Reserved for the launcher's bubblewrap process |

Use `request` for access ahead of time. A `call` can request access itself.
Both take bounding values in `params`. Supply free arguments in `arguments` on each call.
The proposed `lease` defaults to `PT1H`. You can specify hours or minutes, request `lock`,
or use `once` for a single call.

Each socket accepts up to 64 connections independently, so a busy request socket leaves room
on the control socket. Send at most 1 MiB within 10 seconds.

#### Refusals

A refused `request`, `call`, `release` or host-side `revoke` returns a readable `error` and
a `refused` code. Use the code in clients. Protocol errors such as unknown operations and
rejected socket peers have no `refused` field.

| `refused` | Cause |
|---|---|
| `unknown` | Unknown command or capability, or a call on a capability without commands |
| `params` | Invalid bounding object, key or value, missing port field, or a change to command or port parameters in the window |
| `arguments` | Invalid argument object, missing or undeclared argument, or schema violation |
| `reason` | Empty after folding whitespace and control characters |
| `lease` | Invalid duration, `once` outside a call, or `lock` without lock monitoring |
| `unshared` | Grant directory unavailable for mounts |
| `ceiling` | Folder outside allowed roots, denied path or write access requested on a read-only root |
| `instance` | No matching instance |
| `held` | Another launcher holds the exclusive instance |
| `asking` | Identical request pending or four requests open for this capability |
| `blocked` | Temporary block after three consecutive refusals |
| `denied` | Deny action, notification body click treated as denial or unrecognized action |
| `unanswered` | Timeout or notification closed without an answer |
| `failed` | Could not activate the grant, for example by mounting a folder |
| `nogrant` | Grant to release or revoke does not exist |
| `gone` | Caller exited or disconnected before the answer |

### Consent

The host broker builds the notification from the validated request. The app name identifies
the requester. The quoted reason comes from the agent. Review the scope above it before approving.

- **Allow** accepts the proposed lease.
- **Options** opens the request in the Permissions window. Change the lease or narrow a folder request there.
- **Deny** rejects the request. Closing the notification also leaves access ungranted.
  Clicking the body denies the request except on cosmic-notifications, where it opens the window
  because the notification has no buttons.

For commands, the title gives the action and lease. The body lists the bounding values, lease
and **all commands covered by the grant** before the agent's reason. Commands with a free string
that has neither an enum nor a pattern appear first with ⚠. The broker derives this warning
from the schema. Open **Details** to see argument constraints and the actual values for the
pending call. Further calls can use any free arguments the schema allows.

The broker requires a reason. It folds whitespace and control characters into spaces, quotes
the text, escapes markup and displays up to 300 characters. String parameters allow up to
200 characters without controls. Opaque values allow up to 8192 characters and appear as
`sha256:<16 hex digits> (<n> characters)`. Quoting with Go's `strconv.Quote` keeps line separators,
bidirectional controls and zero-width spaces visible.

A sandbox can imitate a prompt, but its buttons cannot grant access. It cannot replace or close
the broker's notification. Unknown actions count as denials. The daemon and window ignore clicks
for one second after a prompt appears or moves.

A notification expires after two minutes. Opening **Options** transfers the request to the
window for up to ten minutes. Each capability allows four pending requests with distinct
parameters. Three consecutive refusals block that capability for two minutes.

Cancelling a blocking request or command call withdraws it. A ticket stays pending when
the client disconnects. Cancelling `wait` stops only that wait. The host journal records each request and outcome without the agent's reason.

## Leases and triggers

| Lease | When it ends |
|---|---|
| `once` | The current host command call finishes |
| `lock` | The graphical session locks or the machine sleeps |
| Duration | The time expires. The window can extend it. |
| `standing` | Release or revocation, until the broker restarts |

All grants end on revocation, release, disappearance of the instance or sandbox shutdown.
Results already returned remain usable. For example, a certificate stays valid until its own
expiry. Use a short `maxValidity` for commands that issue credentials.

At most once every ten minutes, the MCP server reminds the agent to release unneeded grants
older than 15 minutes. The reminder uses age because the daemon cannot tell whether a folder
or socket is still in use.

## Standing grants

Set `permissions.grants` to approve commands, sockets or ports every time the broker starts.
For a permanent folder, use a [bind](../README.md#mounts). This example lets the host user
connect to a development server in the sandbox.

```nix
permissions.grants.dev-server = {
  capability = "port";
  params = { protocol = "tcp"; port = 3000; };
};
```

The capability defaults to the grant name. If an instance is missing or another launcher holds
it, the broker warns and skips the grant. A later request or call with the same bounding values
can activate it without a prompt.

Revoking or releasing a standing grant restores prompts until the broker restarts.
To remove it permanently, delete the entry from the configuration and rebuild.

## MCP

Enabling the broker adds the `permissions` MCP server. It reads the tool list from the generated
configuration at startup, so it can list tools even before the host daemon responds.

- `list`: what can be granted, with instances, and what is granted.
- `request(capability, params, reason, lease)` returns a grant if already covered. Otherwise it
  prompts on the desktop. With [authenticator approvals](#authenticator-approvals) it returns
  a ticket immediately and offers `approve(id, code)` and `wait(id)`. Without enrollment
  it waits for the desktop answer. The grant includes the mount path for a folder, the socket
  path for a host socket or the addresses the host reaches for a port.
- `release(grant)`, `status`.
- `<capability>_<command>` for every declared host command, taking the bounding arguments of the capability, the free
  ones of the command, `reason` and `lease`. A call that needs permission blocks for a desktop answer.

Claude Code defers MCP tools behind its tool search, so a declared command costs a tool name until it is used.

### Authenticator approvals

Enable `permissions.broker.totp = true;` alongside `permissions.broker.enable = true;` on each
launcher where you trust the agent to read the request back accurately. Anyone who sees a live
code, including the agent or a reader of the transcript, can race to use it for **any** request
on an enabled launcher. TOTP authenticates possession of the code. It signs no request details.
The ordinary desktop prompt remains available.
At startup the MCP server offers `wait` and `approve` only if the broker confirms enrollment
within two seconds. With a missing or invalid secret the other tools still work. Restart the
MCP server after enrollment to pick up the new tools.

Enroll once on the host. Create a private directory (mode 0700) named `.totp` under the
Home Manager data directory's `agent-sandbox` directory (normally
`~/.local/share/agent-sandbox/.totp`). Generate a fresh 20-byte random secret on the host.
Write its uppercase, unpadded Base32 encoding to `secret` inside that directory (mode 0600).
Enter the same secret in the phone authenticator as a time-based account with SHA-1, six digits
and a 30-second period. Keep the secret out of the Nix store, the sandbox and the conversation.
All enabled launchers under this state root share the secret and the `attempts` file.
Leave that file in place across restarts.

1. The agent calls `request`. For a command, request the capability with its bounding
   arguments before calling it. Single-call leases still use the desktop. If there is no
   covering grant the broker posts one notification and returns its ticket. Up to four
   asynchronous requests can be pending per broker. Restarting it drops the tickets.
2. Either answer on the desktop or give the agent a fresh code after hearing the scope
   and lease. The agent submits the ticket ID and code to `approve`, or calls `wait` with
   the same ID to collect the desktop result. The first answer the broker accepts wins.
   A desktop denial ends the request. A winning code dismisses the notification.
3. Each ticket allows one code attempt within two minutes. An invalid code leaves the
   desktop prompt available. Opening Options extends only the desktop deadline. The broker
   accepts the previous, current or next 30-second step. The matched step must be newer
   than the last one accepted across all enabled launchers. A valid code can be spent
   even if a desktop answer wins during verification.
   After an invalid code the delay starts at five seconds and doubles up to 2560 seconds.
   After success wait for the next code before approving another request.

## Overview

The **Configuration** tab lists mounts, enabled features, devices, D-Bus rules, network access
and resources supplied by the module, including the Wayland socket, Nix store and `/run/permissions`.
It marks absent devices and optional binds as missing. To change these settings, edit the launcher
configuration and rebuild.

## Threat model

The [threat model](../models/README.md) lists the trusted processes, what the sandbox can control
and which properties the Alloy models and tests check.
