# agent-sandbox

Run Claude Desktop or [Paseo](https://github.com/getpaseo/paseo) in a [nixpak](https://github.com/nixpak/nixpak)
bubblewrap sandbox on NixOS. You need Linux 6.8 or later, Home Manager and a user in the `users` group.

Each launcher has its own home, network namespace and Nix store. Agents can use `nix shell` and `nix build`
without access to the host's Nix daemon. By default they can reach the internet and your LAN.
[Network](#network) explains how to restrict that access.

## Usage

Add `inputs.agent-sandbox.url = "github:orbit-online/agent-sandbox";` to your flake.
In a NixOS module with Home Manager and `inputs` in scope, give Claude Desktop write access to one project.

```nix
{
  imports = [ inputs.agent-sandbox.nixosModules.agent-sandbox ];
  home-manager.sharedModules = [ inputs.agent-sandbox.homeModules.claude-desktop ];
  home-manager.users.alice.agent-sandbox.claude-desktop = {
    enable = true;
    permissions.mounts."/home/alice/src/project".rw = true;
  };
}
```

Run `claude-desktop`. To load the sandbox guide in Claude Code, add
`@/etc/agent-sandbox/environment.md` to `~/.claude/CLAUDE.md`.
For a launcher that runs several agent CLIs, see [Paseo](#paseo).

### Mounts

Key `permissions.mounts` by the path **inside** the sandbox. A bind uses the same path on the host
unless you set `src`. Use `{uid}` in a destination for the numeric user ID.
New binds are read-only unless you set `rw = true`. To omit an inherited mount, set its `enable` to `false`.

| If the source is missing | What happens at launch |
|---|---|
| `missing = "fail"` (default) | The launcher stops with an error. |
| `missing = "skip"` | The launcher skips the bind. Use this for optional files. |
| `missing = "create"` | The launcher creates a private directory and any missing parents. It refuses an existing directory owned by another user. |

**Shared writable directories can expose hidden files.** If two launchers share a writable directory,
one can rename or remove a mount point used by the other. The other sandbox then sees the underlying files.

By default, `/tmp` is a private tmpfs. The sandbox's sysfs at `/sys` shows host devices but only its own
network interfaces. Set `permissions.mounts."/sys".type = "bind";` to expose the host's sysfs.
To expose only CPU information, start with an empty tmpfs and bind the CPU directory.

```nix
permissions.mounts."/sys".type = "tmpfs";
permissions.mounts."/sys/devices/system/cpu" = { };
```

The launcher mounts the sandbox's cgroup at `/sys/fs/cgroup` in all three cases.
With `gpu` enabled, nixpak also binds `/sys/dev/char` and `/sys/devices/pci0000:00` for the drivers.

### Identity

The sandbox uses your username, UID, primary group and home path by default.
You can change the name and home without changing the UID.

```nix
user = {
  name = "user";
  home = "/home/user";
};
```

This also sets `USER`, `HOME`, the home mount and the app's initial working directory.
A group named after you follows the new username. Other binds keep their original paths.

The launcher reads the hostname from the first nonblank, noncomment line of `/etc/hostname`.
The default is the sandbox name.
It needs a readable hostname to start. The default `/etc/hosts` resolves that name to loopback.
The launcher generates a persistent `machine-id` and uses it to find the journal. Host journal mode
requires a readable machine ID.

The generated `passwd` and `group` files include root, your account, nobody and your groups.
To expose all host accounts, bind the host files directly.

```nix
permissions.mounts."/etc/passwd".src = "/etc/passwd";
permissions.mounts."/etc/group".src = "/etc/group";
```

**Choose dedicated paths for generated files.** The launcher leaves the original host files and
Nix store sources alone. At any other source it rewrites `passwd` and `group` on each launch and
creates `machine-id` if missing.

### Features

Set `features.<name>.enable = true` on a launcher. The Permissions window and the environment guide
show each enabled feature's description and risk.

| Feature | Default | Access and risk |
|---|---|---|
| `notifications` | Follows uplink | The host may fetch content referenced by a notification, even with sandbox networking disabled. |
| `open-uri` | Follows uplink | Any sandbox process can send a URL to the host browser, even with networking disabled. |
| `tray` | Off | Closing the window hides the app. The tray can display arbitrary sandbox data on the host. |
| `kvm` | Off | Exposes the KVM driver through `/dev/kvm` for VMs and NixOS tests. |
| `gpu` | Off | Shares host graphics drivers, `/dev/dri`, NVIDIA nodes if present and `/etc/egl`. Requires `hardware.graphics`. |
| `cuda` | Off | Adds `/dev/nvidia-uvm` for CUDA alongside `gpu`. |
| `audio` | Off | Direct access to PipeWire and PulseAudio can include microphone, camera and screen capture streams. |
| `keep-awake` | Off | Prevents sleep during work. On Plasma the sandbox can also release other apps' sleep inhibitors. |
| `request-send` | Off | A [host proxy](#request-send) makes HTTP requests with your credentials, including writes. |

Device access exposes the host kernel to driver bugs that could let a process escape the sandbox.
Without `gpu`, the app uses software rendering and has no WebGL. Use `permissions.devices` for
individual device nodes. You can group permissions into a feature of your own.

```nix
agent-sandbox.claude-desktop.features.notes = {
  enable = true;
  description = "The notes folder, read-only";
  permissions.mounts."/home/alice/notes" = { };
};
```

### Other launcher options

| Option | Use |
|---|---|
| `path`, `extraPath` | Install packages or put directories ahead of them on PATH. |
| `env`, `units` | Set environment variables or define user units inside the sandbox. |
| `permissions.bus` | Allow session bus calls through the D-Bus proxy. |
| `instructions` | Supply agent instructions. Claude Desktop writes managed memory to `/etc/claude-code/CLAUDE.md`. See [Paseo](#paseo) for other agents. |
| `environmentFile`, `environmentText` | Replace the start of the [environment guide](#memo) or append notes. |
| `sandbox` | Pass extra configuration to nixpak. |

See the [common options](nix/home/sandbox/options.nix), [feature modules](nix/home/sandbox/)
and [Claude Desktop package option](nix/home/claude-desktop/app.nix).

## Network

Each sandbox has its own network namespace. The launcher controls the netkit pair with two switches.

| `permissions.network.enable` | `permissions.network.uplink.enable` | Access through the pair |
| --- | --- | --- |
| false | false (default when disabled) | No pair or port grants |
| true (default) | false | The host user can connect to granted ports |
| true | true (default when enabled) | Granted ports, Internet and LAN |

For local models with a web UI, set `permissions.network.uplink.enable = false;` and enable the permissions broker.
The sandbox can reply to the host over IPv4 and IPv6 even without an uplink. Automatic DNS, mDNS, notifications
and opening links on the host default off. Devices added by hooks and access through host sockets are independent.

With an uplink, [einat](https://github.com/EHfive/einat-ebpf) translates IPv4 and IPv6 traffic
to the host's address. **LAN services that trust the host also trust the sandbox.**
The netkit filters block connections to host services, other sandboxes, VPN routes, container
bridges, link-local addresses and other interfaces' subnets. Inbound traffic is limited to replies
and connections from the host user to granted ports.

`nameservers` accepts IPv4 and IPv6 addresses. By default the launcher asks systemd-resolved or
NetworkManager for the default uplink's DNS servers. It ignores split DNS and VPN resolvers.
Without either service, set the addresses explicitly. The host's loopback resolver is unreachable.
With no uplink, explicit addresses still work if a device added by `permissions.network.hooks`
can reach them. Hooks run in the sandbox network namespace in name order, before the app starts.

The host uses `netns-netkit` with `cap_net_admin` and `cap_bpf`, plus the einat and sandbox-uplink
services. Physical Ethernet and Wi-Fi interfaces qualify automatically. A bridge or bond takes the
place of its member interfaces. To restrict eligible uplinks, set this NixOS option.

```nix
agent-sandbox.network.uplinks = [ "enp3s0" "wlan0" ];
```

Restarting einat drops active NAT connections. A rebuild that changes einat or sandbox-uplink
triggers that restart. The sandbox address range `169.254.100.0/22` conflicts with LAN clients
in that range trying to reach the host.

## Apps

The Home Manager options live under `agent-sandbox.<app>`. Each app has a default launcher.
Add another under `launchers.<name>` for a separate sandbox. Use `agent-sandbox.launcherModules`
to configure every launcher across apps.

For example, `claude-desktop.launchers.work` gives you the command `claude-desktop-work`.
The same sandbox name identifies its state directory, user units, slice, journal namespaces
and host hooks. All launchers share the runtime directory `$XDG_RUNTIME_DIR/agent-sandbox/`.
The full name can contain up to 47 characters, leaving 32 for a Claude Desktop suffix or 41 for Paseo.

The [core](nix/home/sandbox/) takes an app descriptor and its modules.
See [Claude Desktop](nix/home/claude-desktop/default.nix) and [Paseo](nix/home/paseo/default.nix).

### New-agent link

Both default launchers register `agent://new?q=PROMPT`. Claude Desktop forwards it to
`claude://code/new?q=PROMPT` with the prompt ready to edit. Paseo shows a Start button for each available provider
and waits for you to choose one. Select the handler in Home Manager.

```nix
xdg.mimeApps.defaultApplications."x-scheme-handler/agent" = "sh.paseo.Paseo.desktop"; # or com.anthropic.Claude.desktop
```

### Paseo

Paseo includes no agent CLIs by default. Add the ones you want to `path` at the default priority
to keep the standard tools.

```nix
home-manager.sharedModules = [ inputs.agent-sandbox.homeModules.paseo ];
home-manager.users.alice.agent-sandbox.paseo = {
  enable = true;
  path = lib.mkOptionDefault [ pkgs.claude-code ];
  permissions.mounts."/home/alice/src/project".rw = true;
};
```

Run `paseo` to start the desktop. Once it's running, `paseo .` opens the current project if
the directory is mounted at the same path. You can also pass a link such as
`paseo://h/<server>/agent/<agent>`, `paseo://h/<server>/workspace/<workspace>`,
`paseo://settings` or the [new-agent link](#new-agent-link). Other arguments invoke the CLI.

Each launcher keeps `~/.paseo`, `~/.config/Paseo`, `~/.claude`, `~/.claude.json` and `~/.codex` in
its own home. Bind only the state you want to share. To keep Claude Code scratchpads across
sandbox restarts, bind a dedicated host directory under `/tmp` to `/tmp/claude-{uid}`
with `rw = true` and `missing = "create"`.

#### Agent configuration

Paseo supplies the environment guide, launcher instructions and MCP servers to each agent.
Set `environmentDoc = false` to omit the guide while keeping the other two.

| Agent | Destination | What wins on conflict |
|---|---|---|
| Claude Code | Managed instructions in `/etc/claude-code/CLAUDE.md`, servers in `~/.claude.json` | Your server wins by name. If you bind the JSON file from the host, manage its servers yourself. |
| Codex | `/etc/codex/config.toml` | Your `~/.codex/config.toml` takes precedence. Use `codex.settings` for system settings other than `developer_instructions` and `mcp_servers`. |
| OpenCode | `/etc/opencode/opencode.json` | The sandbox wins by server name. OpenCode combines instruction files, including those from user configuration. |

#### Settings

Each launch applies `settings` to `~/.paseo/config.json`, including a writable host copy.
Objects merge by key and lists are replaced in full. Edits in Paseo to managed keys last until
the next launch. Remove a key from `settings` to leave its current value under Paseo's control.

```nix
agent-sandbox.paseo.settings = {
  daemon.relay = { enabled = true; endpoint = "relay.example.org:443"; useTls = true; };
  app.baseUrl = "https://paseo.example.org";
};
```

Dictation defaults to off to avoid a 631 MB download. The relay defaults to off in a fresh home.
Settings enter the Nix store, so the module rejects `daemon.auth`. Set a password with
`paseo daemon set-password`. Manage plugins through the separate `plugins` option.

The daemon initially listens on `127.0.0.1:6767` inside the sandbox without a password.
A port grant alone cannot reach that address. For host access, set a password, set
`daemon.listen` to `0.0.0.0:6767`, restart Paseo and grant the port.

#### Plugins

```nix
agent-sandbox.paseo.plugins = {
  review = pkgs.fetchFromGitHub { owner = "acme"; repo = "paseo-review"; rev = "v1.2.0"; hash = "…"; };
  mine = { source = "${./my-plugin}"; enabled = false; };
};
```

Plugins run with the daemon's access. Paseo provides `@getpaseo/plugin` and `zod`.
Bundle other dependencies in `node_modules` because Paseo skips the build step for store plugins.

- A plugin installed through Paseo wins if it has the same ID.
- Launching restores missing configured plugins, updates their paths and removes entries dropped from Nix.
- `enabled` sets the initial state. After installation use **Settings → Plugins**.
- Configuring a plugin sets `pluginsEnabled` only if you haven't set it yourself.

## Launching

The launcher starts a user unit. On the first launch after a rebuild the splash shows progress
as it copies the sandbox closure. After ten seconds you can abort. In a terminal, Ctrl-C also
cancels startup. If the app fails, the splash shows the error and the last lines of output.

Set `splash.logo`, `splash.logoDark` and `splash.agentLogo` to image files or `null` to hide them.

## memo

The launcher mounts four read-only files under `/etc/agent-sandbox/`.

| File | Contents |
|---|---|
| `core.memo` | [Common sandbox instructions](nix/home/sandbox/environment.memo) |
| `app.memo` | App instructions, for example [Claude Desktop](nix/home/claude-desktop/environment.memo) |
| `launcher.memo` | Mounts, features, journal and PATH. Injects `environment.container`, `environment.app` and capability flags. |
| `environment.md` | A guide for agents that don't use memo. The old path `/etc/claude/environment.md` links here. |

To use [memo](https://github.com/orbit-online/agent-memos), add the package to `path` with
`lib.mkOptionDefault`, supply its config through `files`, and list `/etc/agent-sandbox/*.memo`
after the embedded stores. Start each session with `session.phase=start`. For more detail,
query `topic=agent-sandbox` with a `component` or `aspect`. In Paseo, set `environmentDoc = false`
when your instructions already load the stores.

Set `files."/etc/agent-sandbox/app.memo".enable = false` to omit the app store or set its
`source` to replace it. Keep the launcher store if your filters use its injected attributes.
The guide is rendered separately. Use `environmentFile` to replace its opening section
both on disk and in the instructions Paseo embeds.

## MCP servers

With `programs.mcp.enable`, launchers inherit Home Manager's
[`programs.mcp.servers`](https://nix-community.github.io/home-manager/options.xhtml#opt-programs.mcp.servers).
The broker adds `permissions`. Claude Desktop also supplies `claude-code` and a `filesystem` server
for mounts with `mcp` enabled.

Override individual fields under `mcpServers.<name>`. This example changes two inherited servers.

```nix
agent-sandbox.claude-desktop.launchers.offline.mcpServers = {
  github.enabled = false;
  notes.args = [ "--read-only" ];
};
```

Only local servers with a `command` can run. Disable inherited remote servers to avoid an evaluation
error. Servers run inside the sandbox. Make any required files and sockets available there.
The Home Manager wrapper reads environment files at startup.

### Notices

A server can wake a session by sending one JSON object per line to `$AGENT_SANDBOX_NOTIFY`.

```json
{"session": "<id>", "server": "<name>", "content": "<text>"}
```

Use the session ID the agent supplied and the server name from the MCP config.
`content` accepts up to 2,000 characters of plain text and forbids `<` and `>`.
The app drops malformed lines. A valid notice starts a turn wrapped in
`<mcp-event server="<name>">`. If the session can't accept it, Paseo drops the notice.
Claude Desktop starts a new session in the old folder, falling back to the home directory.

## Shell in the sandbox

Run `claude-desktop --shell` or choose **New shell** from the desktop entry.
The launcher starts the app if needed and opens a login shell in its sandbox.
The desktop action uses [xdg-terminal-exec](https://gitlab.freedesktop.org/terminal-wg/specifications).
Choose your terminal in `xdg-terminals.list`.

## Permissions

Set `permissions.broker.enable = true` to let the agent request access while the sandbox runs.
Declare host folders, sockets and commands under `permissions.folders`, `permissions.sockets`
and `permissions.commands`. Networked launchers also support port grants.

Answer requests in the host notification. Choose **Options** or the launcher's **Permissions**
action to inspect arguments, choose a duration, revoke grants or review calls.
For access that should survive a restart, see [standing grants](docs/permissions.md#standing-grants).
See the [permissions guide](docs/permissions.md) for the full configuration.

![Two requests waiting: a folder, and GET requests to a service with the call asking](docs/images/permissions-requests.png)

![Live grants: a Windows VM expanded with what it covers and its calls, a folder and a standing grant](docs/images/permissions-granted.png)

### request-send

Enable `request-send` to let the agent send authenticated HTTP requests through a host proxy
such as kmsproxy. The service sees **your identity**. Each grant covers one origin.

| Capability | Allowed methods |
|---|---|
| `request-send` | GET |
| `request-send-write` | GET and POST |

```nix
agent-sandbox.claude-desktop = {
  permissions.broker.enable = true;
  features.request-send = {
    enable = true;
    origins."https://helpdesk.example.com" = { proxy = "https://localhost:8090"; ca = "/var/lib/local-ca/ca.crt"; };
  };
  permissions.grants.request-send.params.origin = "https://helpdesk.example.com";
};
```

This example preapproves reads. Without a standing grant, both capabilities require consent.
Inspect the full POST body in **Options** before granting a single call or a lease.

The agent supplies the method, path, query and optional JSON body. The host command fixes
the origin, headers, proxy and trust roots. It uses CONNECT and TLS 1.3, trusting the configured
CA for both endpoints. It never follows redirects. The result contains `status`, `content_type`
and `body`. Responses must be UTF-8 and at most 8 MiB.

## State and maintenance

The default state directory is `$XDG_DATA_HOME/agent-sandbox/<app>[-<name>]`,
for example `~/.local/share/agent-sandbox/claude-desktop`. A launcher can bind its own
state directory. Other launchers' state directories are off limits.

| Path inside the sandbox | What survives a restart |
|---|---|
| `$HOME` | Files in `home/` |
| `/nix` | The private store in `nix/` |
| `/etc` | Generated identity files in `etc/` and explicit mounts |
| `/tmp` | Claude Desktop binds its scratchpads from `/tmp/agent-sandbox-<user>-claude-desktop[-<name>]` on the host. A host reboot clears them. |
| `/run`, `/var` | Only explicit persistent mounts |

The root filesystem is read-only. The launcher migrates an older `~/.local/share/<app>[-<name>]`
directory if it contains a `home/` directory and the destination does not exist. An existing
destination, even an empty one, leaves the old directory in place.
Remapped paths start fresh, leaving the old copies in the state directory.
The launcher removes the obsolete `tmp-scratchpad/` directory on startup.

### Moving the store

**Use dedicated directories.** If the identity record is missing, unreadable or no longer matches
the store directory, the launcher deletes both source directories and copies the closure again. By default `/nix/store`
follows `/nix`. For separate disks, set both sources.

```nix
permissions.mounts."/nix".src = "/mnt/data/claude-desktop-nix";
permissions.mounts."/nix/store".src = "/mnt/fast/claude-desktop-store";
```

The identity record sits beside the source of `/nix`, here `/mnt/data/claude-desktop-nix-store.id`.
Keep it out of writable binds.

You can also move the home and generated identity files. This example assumes
`launchers.offline.user.home = "/home/user";`.

```nix
launchers.offline.permissions.mounts = {
  "/home/user".src = "/mnt/data/offline/home";
  "/etc/machine-id".src = "/mnt/data/offline/etc/machine-id";
  "/etc/passwd".src = "/mnt/data/offline/etc/passwd";
  "/etc/group".src = "/mnt/data/offline/etc/group";
  "/nix".src = "/mnt/data/offline/nix";
};
```

The module rejects sources under a writable bind where a sandbox could substitute a symlink
before the launcher uses them.

### Garbage collection

The launcher pins host store paths at `$XDG_RUNTIME_DIR/agent-sandbox/<sandbox>-store-roots`
until the next launch or logout. This keeps a running sandbox usable across host rebuilds.

The sandbox's user manager collects its private store after a rebuild changes the closure
and weekly by default. Missed runs catch up at startup. Set `storeGc.frequency` to a systemd
`OnCalendar=` expression or `null` to disable scheduled runs. Rebuilds still trigger collection.

### Troubleshooting cgroups

The launcher requires `nsdelegate` on the host's cgroup2 mount. A later mount in the host cgroup
namespace can clear it system-wide. If Cilium's `mount-cgroup` init container does this, set
`cgroup.autoMount.enabled=false` and `cgroup.hostRoot=/sys/fs/cgroup` in the Helm values.
To restore the options until the next such mount, run as root and then restart the app.

```sh
mount -o remount,nsdelegate,memory_recursiveprot,memory_hugetlb_accounting /sys/fs/cgroup
```

### Logs

Run `journalctl --namespace=claude-desktop` for the launcher, brokers and D-Bus proxy.
Substitute your sandbox name for other launchers. Add `-t dbus-proxy -p warning` for bus refusals.

`permissions.journal` selects where sandbox processes log.

| Mode | Storage and access |
|---|---|
| `host` (default) | Host journald namespace `<sandbox>_sandbox`. The sandbox reads both namespaces and writes only its own. Entries expose the host's hostname, machine ID and boot ID. |
| `sandbox` | Private journal in `journal/` under the state directory. Treat these files as untrusted. Running `journalctl --directory` on the host parses data the sandbox controls. |
| `volatile` | Private journal in `/run`, discarded at shutdown. |

The private modes expose no host journal. They default to 512 MiB on disk and 64 MiB in memory.
Override `files."/etc/systemd/journald.conf.d/size.conf".text` or `.source` to change those limits.

The app logs stdout and stderr together under its sandbox name. The launcher follows new entries
for startup and error messages. Any sandbox process can write under that name.
In host mode a burst of output can trigger journald's rate limit and drop the ready message,
leaving the splash open. The private modes disable rate limiting.

For the namespace layout and threat model see [models/README.md](models/README.md).
For development and testing see [AGENTS.md](AGENTS.md).
