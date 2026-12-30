# agent-sandbox

agent-sandbox runs the desktop app of an AI agent in a bubblewrap sandbox on NixOS, built with
[nixpak](https://github.com/nixpak/nixpak). The apps are Claude Desktop and [Paseo](https://github.com/getpaseo/paseo),
which runs agent CLIs such as Claude Code and Codex. It needs Linux 6.8 or later and Home Manager.

The sandbox sees only the paths you bind in, has a Nix store of its own, so `nix shell` and `nix build` work without the
daemon of the host, and leaves only through the physical uplink with the default route (Network). The agent inside
gets a doc of its sandbox at `/etc/agent-sandbox/environment.md`.

How it fits together, namespace by namespace, and the threat model:
[`models/README.md`](models/README.md). Working on the repo: [`AGENTS.md`](AGENTS.md).

## Usage

Import both modules and enable the Home Manager one per user:

```nix
{
  inputs.agent-sandbox.url = "github:orbit-online/agent-sandbox";

  # In the NixOS configuration
  imports = [ inputs.agent-sandbox.nixosModules.agent-sandbox ];
  home-manager.sharedModules = [ inputs.agent-sandbox.homeModules.claude-desktop ];
  home-manager.users.alice.agent-sandbox.claude-desktop = {
    enable = true;
    # Keyed by the path in the sandbox, `src` is the host path (default: the same)
    permissions.mounts."/home/alice/src/project".rw = true;
  };
}
```

The NixOS module, the host side of every app's sandboxes, installs
`netns-netkit` for group `users`, so the user has to be in it, and needs Linux
6.8 or later. Then add `@/etc/agent-sandbox/environment.md` to `~/.claude/CLAUDE.md`. The doc was at
`/etc/claude/environment.md` before, and that path still links to it.

What a launcher reaches outside the sandbox is set under `permissions`. From the start: `permissions.mounts` (each
a `bind` of a host path, the default, with `missing`: `fail`, `skip` or `create` when its source isn't there, or a
`tmpfs` or a `sysfs` of its own), `permissions.devices` (device nodes, by
path), `permissions.bus` (names on the session bus, through the D-Bus proxy), `permissions.network.enable` (off: a
netns with `lo` alone, for local models, and what the hooks set up), `permissions.network.mdns` (`.local` names; on with the uplink) and
`permissions.network.hooks` (executables run in the netns at launch, by name and in that order). On request, through the broker (see Permissions): `permissions.commands`, `permissions.sockets`,
`permissions.folders` and `permissions.grants`. Each is an attrset, so one entry can be overridden or turned off
(`permissions.mounts."/srv/x".enable = false`).
Where two launchers bind one folder read-write and one of them binds something below it, the other can detach that
bind by renaming or removing its mount point; the first then sees what the folder itself holds at that path.

The core's own mounts are entries of `permissions.mounts` too: `/tmp` a tmpfs, `/sys` a sysfs of the sandbox's own,
which shows the devices of the host and of the network devices only the sandbox's. `"/sys".type = "bind";` gives the
sandbox the host's `/sys` instead, and a tmpfs with the parts you want bound in shows less:

```nix
permissions.mounts."/sys".type = "tmpfs";
permissions.mounts."/sys/devices/system/cpu" = { };
```

The launch mounts the cgroup of the sandbox at `/sys/fs/cgroup` on top of either. With `gpu` on, such a `/sys` takes
`/sys/dev/char` and `/sys/devices/pci0000:00` too, the parts nixpak binds for the GPU drivers.

The identity the sandbox shows is five more entries, in `/etc`: `hostname` holds the name of the sandbox,
`claude-desktop[-<name>]`, and `hosts` names it; `machine-id` is an id the launcher makes once and keeps; `passwd` and
`group`, which the launcher writes before every launch, hold root, your account (its uid and primary group as on the
host, its name and home those of `user.name` and `user.home`), nobody and your groups. The launcher writes these three
at the sources of their mounts, by default in `etc/` of the state dir. Give one another source to change it, for
example every account of the host:

```nix
permissions.mounts."/etc/passwd".src = "/etc/passwd";
permissions.mounts."/etc/group".src = "/etc/group";
```

The launcher leaves a source alone that is the file of the host at the same path or a store path, such as one of
`pkgs.writeText`. Any other source is the launcher's: it replaces `passwd` and `group` there at every launch, and
keeps a machine id it finds.

`user.name` and `user.home` are yours by default. Set them for a sandbox that doesn't show them; `USER`, `HOME`, the
mount of the home and the directory the app starts in follow, and a group named after you takes the new name:

```nix
user = {
  name = "user";
  home = "/home/user";
};
```

A bind at a path in your home on the host keeps that path in the sandbox.

The launcher reads `/etc/hostname` and `/etc/machine-id` from the sources their mounts give them, following no link,
so an override counts: it sets the hostname of the sandbox to the first line of the one, and names the journal folder
of the sandbox after the other. Without a hostname it can read the launch fails, naming what it found at
`/etc/hostname`. With `permissions.journal` host it fails without a machine id too, as the output of the app reaches
the launcher through that journal folder.

Features bundle such entries behind a switch, `features.<name>.enable`, with a `description` and a `note` that the
Permissions window and the environment doc show while it is on:

| Feature | Default | Gives | Risk |
|---|---|---|---|
| `notifications` | with the uplink | the notification portal, for the notifications of the app | a way to send data out, also without a network |
| `open-uri` | with the uplink | the OpenURI portal: links open in the browser of the host | a way to send data out, also without a network |
| `tray` | off | a tray icon; closing the window then hides the app | a way to send data out |
| `kvm` | off | `/dev/kvm`, for VMs and NixOS tests inside | a KVM bug is a way out |
| `gpu` | off | `/dev/dri`, the graphics drivers of the host (`hardware.graphics` on), the NVIDIA nodes where they exist, `/etc/egl` | a driver bug is a way out |
| `cuda` | off | `/dev/nvidia-uvm`, for CUDA beside `gpu` | a driver bug is a way out |
| `audio` | off | the PipeWire and PulseAudio sockets | microphone, camera and screen-cast streams, unmediated |
| `keep-awake` | off | the app keeps the machine awake while a session works | on Plasma the sandbox can release the holds of other apps |
| `request-send` | off | HTTP requests as you through a proxy on the host (below) | what a write does there is done as you |

Without `gpu` the app renders in software, with no WebGL. For less than `gpu`, list the nodes you want in
`permissions.devices`.

Add your own:

```nix
agent-sandbox.claude-desktop.features.notes = {
  enable = true;
  description = "The notes folder, read-only";
  permissions.mounts."/home/alice/notes" = { };
};
```

Other options: `extraPath` (directories ahead of the PATH packages),
`nameservers` (the DNS servers of the sandbox; empty follows the host's resolved or NetworkManager),
`environmentFile` (your own version of the environment doc, rendered from the core's memo store
[`environment.memo`](nix/home/sandbox/environment.memo) and the app's
[`environment.memo`](nix/home/claude-desktop/environment.memo)), `environmentText`
(appended to it), `instructions` (text for the agents in the sandbox, which each app writes where its agents read
instructions: Claude Desktop in the managed memory of Claude Code, `/etc/claude-code/CLAUDE.md`, and Paseo as in
Paseo), `env`, `path`, `units` (of the sandbox's `systemd --user`), `splash` (see Launching) and
`sandbox` (extra nixpak configuration). The descriptions are in the feature modules in
[`nix/home/sandbox/`](nix/home/sandbox/), the general ones in
[`options.nix`](nix/home/sandbox/options.nix), and Claude Desktop's own (`package`) in
[`nix/home/claude-desktop/`](nix/home/claude-desktop/).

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

With the uplink enabled, the eBPF programs on the pair let the sandbox out
only through the physical uplink with the default route (Ethernet or Wi-Fi, IPv4 and IPv6), NATed by
[einat](https://github.com/EHfive/einat-ebpf). It reaches the internet and the LAN of that uplink and nothing else,
whatever the host firewall says: no service on the host, no subnet of another NIC, no VPN route, container bridge,
link-local address (a cloud metadata service) or other sandbox. The LAN sees it at the address of the host, so a LAN
service that trusts the host trusts the sandbox too. Nothing reaches it but replies, and processes of the user on the
host on a port granted to it (Permissions). The privileged parts are the helper `netns-netkit` (`cap_net_admin`,
`cap_bpf`) and two system services, einat and `sandbox-uplink`.

The uplinks are by default the physical NICs, a NIC enslaved to a bridge or bond counting as that bridge or bond,
found again when a NIC appears. To pick them yourself:

```nix
agent-sandbox.network.uplinks = [ "enp3s0" "wlan0" ];
```

A rebuild that changes einat or sandbox-uplink restarts einat, which drops its NAT state: running sandboxes lose
their open connections, and new ones work. A LAN host with an address in 169.254.100.0/22, the block of the
sandboxes, can't reach the host.

## Apps

The sandbox's core, [`nix/home/sandbox/`](nix/home/sandbox/), takes an app's
descriptor: its name, app ID, the names the user and the agent see, its part of
the environment doc, and the modules that build the app in the core's FHS env.
Claude Desktop is one:
[`nix/home/claude-desktop/default.nix`](nix/home/claude-desktop/default.nix),
Paseo the other: [`nix/home/paseo/default.nix`](nix/home/paseo/default.nix).
Each app's Home Manager module is `agent-sandbox.<app>`, with the options above
and `launchers.<name>` for more sandboxes of it; `agent-sandbox.launcherModules`
join every launcher of every app.

A sandbox is named `<app>[-<launcher>]` (`claude-desktop`,
`claude-desktop-work`), and so are its wrapper, state dir, units, slice and
journald namespaces. The helpers know it by that name too: `netns-netkit`'s
addresses, primary and pins (`/run/sandbox-uplink/<uid>-<sandbox>`), and the
`<name>` the NixOS module's `agent-sandbox.hooks` get. The launchers of all apps
share `$XDG_RUNTIME_DIR/agent-sandbox/`. A sandbox name has at most 47
characters, so a launcher name of Claude Desktop's at most 32, of Paseo's 41.

### New-agent link

`agent://new?q=PROMPT` starts an agent with the prompt in whichever app the
desktop has as the default for `x-scheme-handler/agent`. Each app's default
launcher registers it: Claude Desktop's wrapper turns it into
`claude://code/new?q=PROMPT`, a new Claude Code session with the prompt in its
box, and Paseo asks before it starts the agent (below). Pick the app in Home
Manager:

```nix
xdg.mimeApps.defaultApplications."x-scheme-handler/agent" = "sh.paseo.Paseo.desktop"; # or com.anthropic.Claude.desktop
```

### Paseo

```nix
home-manager.sharedModules = [ inputs.agent-sandbox.homeModules.paseo ];
home-manager.users.alice.agent-sandbox.paseo = {
  enable = true;
  # The agents Paseo runs, none by default: added to the default path at its priority, which keeps it
  path = lib.mkOptionDefault [ pkgs.claude-code ];
  permissions.mounts."/home/alice/src/project".rw = true;
};
```

`paseo` launches it like `claude-desktop` does Claude Desktop, with the same options and
`launchers.<name>`, its app ID `sh.paseo.Paseo[.<name>]`. A second launch reaches the running app with:

- an absolute directory, the project to open (`paseo .` works; it must be bound at the same path);
- a link to an agent, a workspace or a screen of Paseo: `paseo://h/<server>/agent/<agent>`,
  `paseo://h/<server>/workspace/<workspace>`, `paseo://settings`;
- the new-agent link `agent://new?q=PROMPT`: Paseo shows the prompt with a Start button for each provider enabled and
  ready, and creates the agent on Start.

Any other argument makes Paseo run as its CLI. Every launcher keeps the state of Paseo (`~/.paseo`, `~/.config/Paseo`)
and of the agents (`~/.claude`, `~/.claude.json`, `~/.codex`) in its own home; bind them to share. No agent CLI is on
`path` by default: add the ones Paseo should run. Claude Code keeps its session scratchpads in `/tmp/claude-<uid>`, on
the tmpfs; a read-write bind there with `missing = "create"`, from a folder in the `/tmp` of the host, keeps them across
restarts of the sandbox, as Claude Desktop does.

Each launch gives the agents the sandbox's doc, the `instructions` of the launcher and its MCP servers:

- Claude Code: an import of the doc, unless `environmentDoc` is off, then the instructions, in its managed
  memory `/etc/claude-code/CLAUDE.md`. The servers go in `~/.claude.json` beside the user's own, whose entry wins a
  name; a `~/.claude.json` bound from the host as a file is left alone, so add the servers there by hand.
- Codex: all three in its system config, `/etc/codex/config.toml`, below `~/.codex/config.toml`, so nothing of Codex's
  is written into the home, bound or not. The text of the doc, unless `environmentDoc` is off, then the
  instructions are its `developer_instructions`. `codex.settings` adds keys of your own to that file, such as
  `analytics.enabled = false`; `developer_instructions` and `mcp_servers` stay the module's.
- OpenCode: all three in its system config, `/etc/opencode/opencode.json`, which OpenCode ranks above every other config
  file, so a server of yours by the same name loses. Your own servers and instructions files add to it. The doc, unless
  `environmentDoc` is off, and the instructions are files in its `instructions`. With neither and no servers
  there is no file.

Each launch also turns Paseo's
dictation off unless set (it downloads a 631 MB model), in `config.json`,
also in a `~/.paseo` bound read-write from the host (Paseo's own home there
too). The relay stays at Paseo's default, off for a fresh home, unless
`settings` turns it on.

`settings` sets Paseo's settings in `config.json`, per launcher:

```nix
agent-sandbox.paseo.settings = {
  daemon.relay = { enabled = true; endpoint = "relay.example.org:443"; useTls = true; };
  app.baseUrl = "https://paseo.example.org";
};
```

Each launch writes them over what the file has (objects key by key, a list
whole): a change made in Paseo to a key set here lasts until the next launch.
To change such a key in Paseo, remove it from `settings`. A key `settings`
doesn't set is left alone, and a setting dropped from `settings` stays in the
file with the value it had. The settings land in the Nix store, so
`daemon.auth` is refused (set the password with `paseo daemon set-password`),
and so is `plugins` (the option below).

`plugins.<id>` installs Paseo plugins from the store, per launcher:

```nix
agent-sandbox.paseo.plugins = {
  review = pkgs.fetchFromGitHub { owner = "acme"; repo = "paseo-review"; rev = "v1.2.0"; hash = "…"; };
  mine = { source = "${./my-plugin}"; enabled = false; };
};
```

Each launch merges them into `config.json`'s `plugins` as directory entries at their store paths, beside the ones
installed in Paseo, one of which wins an ID. A plugin dropped from the config goes, one removed in Paseo comes back
while it is configured, and a new build moves the entry to its new path. `enabled` is the switch as the entry first
lands; after that it is Paseo's (Settings > Plugins). With any plugin configured, `pluginsEnabled` is set to true where
unset, so a `false` of the user's stays. A plugin is trusted code, running as Paseo's daemon does inside the sandbox.
Paseo provides `@getpaseo/plugin` and `zod`; any other dependency must be in the plugin's `node_modules`, as Paseo runs
a plugin's `build` only for what it installs itself.

The daemon listens on `127.0.0.1:6767` in the sandbox, without a password:
the host doesn't reach it, and a grant of `port` 6767 alone doesn't change
that. To reach it from the host, set `daemon.listen` in
`~/.paseo/config.json` to `0.0.0.0:6767`, set a password with Paseo's CLI
(`daemon set-password`), restart Paseo, then grant the port.

## Launching

`claude-desktop` starts the sandbox as a user unit and shows a splash while it
gets ready: the step it's at, with a progress bar while it copies the
sandbox programs into its store (the first launch after a rebuild), until
the app's first window is up. When the start fails, the splash shows why with
the app's last output; so it does when the app ends with an error later. After
10 seconds it offers Abort, which stops the start; so does Ctrl-C when you
started it from a terminal, which gets the same messages. The splash shows
the Orbit logo with the app's icon beside it, smaller: `splash.logo`,
`splash.logoDark` and `splash.agentLogo` take other files, `null` for none.

## memo

What the agent knows of the sandbox is written as memo stores: the core's
(`nix/home/sandbox/environment.memo`) and the app's. The environment doc is
rendered from them. By default the sandbox has them at `/etc/agent-sandbox/core.memo`
and `app.memo`, beside `launcher.memo`, its launcher's own store with its
mounts, features and PATH. That store injects
`environment.container=agent-sandbox`, `environment.app` and the launcher's
network and desktop capabilities. The core memos and the rendered doc use
the same capability filters. To give the agent
[memo](https://github.com/orbit-online/agent-memos), list
`/etc/agent-sandbox/*.memo` in memo's config, right after the embedded stores,
and give each launcher memo's package (`path`, with `lib.mkOptionDefault`) and
its config (`files`). The memos every session needs carry
`session.phase=start`, for memo's lookup at the start of a session; the rest
load by `topic=agent-sandbox` and the `component` or `aspect` they're about.
The environment doc is the fallback for a setup without memo: Paseo's
`environmentDoc = false` keeps it out of the instructions of every agent once
your own instructions load the memos.

The three stores and the rendered doc are ordinary read-only `files` entries.
Set `files."/etc/agent-sandbox/app.memo".enable = false` to omit the app's
store, or set its `source` to supply your own. Keep the launcher store if
your filters use its injected attributes. Changing a mounted store leaves
the rendered doc alone. Use `environmentFile` to replace the start of the doc
both on disk and in the instructions Paseo embeds.

## MCP servers

Each launcher has `mcpServers.<name>`, with the fields of an entry of Home Manager's
[`programs.mcp.servers`](https://nix-community.github.io/home-manager/options.xhtml#opt-programs.mcp.servers).
It starts with `programs.mcp.servers` when `programs.mcp.enable` is on, and
with the sandbox's own servers: `permissions` with `permissions.broker.enable`,
and in Claude Desktop `filesystem` (the mounts with `mcp`, an option of a mount
Claude Desktop adds) and `claude-code`. A launcher changes any field of any of
them, and `enabled = false` leaves a server out:

```nix
agent-sandbox.claude-desktop.launchers.offline.mcpServers = {
  github.enabled = false;
  notes.args = [ "--read-only" ];
};
```

A field set on the launcher replaces the one it would get; the others stay.
The app gets the servers as Home Manager's own clients do, those switched
off left out and `env` files read by a wrapper at the start. They run inside
the sandbox, so what a server needs from the host (a socket directory, its
config file) goes in `permissions.mounts` or `files`. Only local servers
(`command`) work: a remote one has to be switched off, and an entry without a
command, such as a misspelled name, fails the evaluation.

### Notices

A server that watches something for a session (a ticket, an alert) wakes it
through the socket in `$AGENT_SANDBOX_NOTIFY`, which the app listens on. It
writes one JSON object per line:

```json
{"session": "<id>", "server": "<name>", "content": "<text>"}
```

`session` is the id the agent passed the server, which the server's memos
tell it where to find in each app; `server` is the server's name in the
MCP config; `content` is plain text of at most 2000 characters, without `<`
or `>`. The app starts a turn in that session with the content wrapped in
`<mcp-event server="<name>">`, and drops a malformed line. A notice the
session doesn't take starts a new session in Claude Desktop, in the folder of
the old one (the home when the app no longer has it), and is dropped in Paseo.
Where the
variable is unset, or nothing listens, there is no one to wake.

## Shell in the sandbox

The app's launcher entry gets a "New shell" action, which runs
`claude-desktop --shell` in your terminal through
[`xdg-terminal-exec`](https://gitlab.freedesktop.org/terminal-wg/specifications)
(pick the terminal in `xdg-terminals.list`). It's a login shell where the app
runs, with the environment its Code tab gets. If the app isn't running, it
starts it first.

## Permissions

With `permissions.broker.enable`, a launcher runs a broker on the host that grants
the sandbox more while it runs: a folder (`permissions.folders`), a host
socket at a stable address (`permissions.sockets`), declared commands run on
the host (`permissions.commands`) or, with a network, a port of the sandbox
for the host to reach (`port`, built in). The agent asks through the sandbox's
`permissions` MCP server, you answer in a notification and pick how long the
grant lasts, and the Permissions window (the launcher's "Permissions" action,
or Options on the notification) shows what's waiting, what's granted and what
the agent did with it:

![Two requests waiting: a folder, and GET requests to a service with the call asking](docs/images/permissions-requests.png)

![Live grants: a Windows VM expanded with what it covers and its calls, a folder and a standing grant](docs/images/permissions-granted.png)

The design: [`docs/permissions.md`](docs/permissions.md).

### request-send

The feature `request-send` lets the agent make HTTP requests as you to services the sandbox can't reach or can't
authenticate to, through an authenticating proxy of yours on the host, such as kmsproxy presenting your client
certificate. The host sends. It declares two host command capabilities, each bounded by the
service (`origin`) and with one command, `send`:

- `request-send` sends GET requests, for reading.
- `request-send-write` sends GET and POST requests, for writing: what a POST does there is done as you.

Each call runs `request-send send` on the host with the call on stdin: the method, the path and query, and for a
write the body, sent as `application/json`. Each origin has its `proxy` and `ca`: it tunnels to the origin through
the proxy (CONNECT), TLS 1.3 to both, trusting only the CAs in its `ca` for both, which behind a TLS-intercepting proxy
such as kmsproxy is the proxy's CA. It follows no redirects and prints `{"status", "content_type", "body"}`, refused
when the answer is over 8 MiB or not UTF-8. The call only names the request; the command fixes the origin to one of
the module's, its proxy, the headers and the TLS. The sandbox never reaches the proxy, nor anything it could send on
its own.

```nix
agent-sandbox.claude-desktop = {
  permissions.broker.enable = true;
  features.request-send = {
    enable = true;
    # Through the host's kmsproxy, which presents your client certificate and re-signs the origin's with its CA
    origins."https://helpdesk.example.com" = { proxy = "https://localhost:8090"; ca = "/var/lib/local-ca/ca.crt"; };
  };
  # Reads without asking; writes still ask, once or for a lease. By name, which is the capability unless it says another
  permissions.grants.request-send.params.origin = "https://helpdesk.example.com";
};
```

Without a grant in `permissions.grants`, reads ask like writes do. The module adds none: a standing grant is yours to
declare. A call that asks shows its arguments in the Permissions window (Options on the notification), a write's body
whole; allow it once to see each request before it's sent, or for a time to let the agent work on its own.

## State and maintenance

Everything the sandbox keeps lives in
`~/.local/share/agent-sandbox/claude-desktop` on the host (a named launcher in
`claude-desktop-<name>` beside it), unless a config moves a part of it:
`home/` (the sandbox's `$HOME`), `nix/` (its store, at `/nix`) and `etc/` (the
machine id, `passwd` and `group` of the sandbox). Claude Code's temp dir with
the session scratchpads, `/tmp/claude-<uid>`, is bound from `/tmp/agent-sandbox-<user>-claude-desktop[-<name>]`
in the `/tmp` of the host: it survives restarts of the sandbox, not of the host.
The rest of `/tmp` is a tmpfs, as are `/etc`, `/run` and `/var`: what the
sandbox writes there is gone on restart. `/` itself is read-only. A launcher
may bind anything of its own state dir; no launcher may bind another's.

The store can live elsewhere, on another disk for example, by the sources of
its two mounts. `/nix/store` follows the source of `/nix` unless set as well:

```nix
permissions.mounts."/nix".src = "/mnt/data/claude-desktop-nix";
permissions.mounts."/nix/store".src = "/mnt/fast/claude-desktop-store";
```

Both directories belong to the sandbox alone: a launch that doesn't find the
store directory it recorded deletes both and copies the closure in afresh. The
record lies beside the source of `/nix`, named after it: `nix-store.id` in the
state dir by default, `/mnt/data/claude-desktop-nix-store.id` above.

The home and the identity files move the same way, by the sources of their
mounts, the home by the path in the sandbox, `user.home` (`/home/user` here). A
launcher with all of it in one folder of its own:

```nix
launchers.offline.permissions.mounts = {
  "/home/user".src = "/mnt/data/offline/home";
  "/etc/machine-id".src = "/mnt/data/offline/etc/machine-id";
  "/etc/passwd".src = "/mnt/data/offline/etc/passwd";
  "/etc/group".src = "/mnt/data/offline/etc/group";
  "/nix".src = "/mnt/data/offline/nix";
};
```

The sandbox writes the home and the store, the state script works in the home,
and the launcher writes the identity files: an assertion refuses a source of
any of them beneath the source of a read-write bind, where the sandbox could
put a link in its place.

A launcher whose state is still at the earlier `~/.local/share/<app>[-<name>]`
moves it to the new place at its first start, if nothing is there yet, and
says so on the splash. It moves the folder whole: a part whose source a config
moved starts afresh there, and the old copy stays in the state dir. When it
can't, the start fails with the command to run.
Every start removes `tmp-scratchpad/` from the state dir, where the scratchpads
were kept before, and warns on the splash when it can't.

The sandbox's store paths are bound from the host's store, so the launcher
roots them there too, at `$XDG_RUNTIME_DIR/agent-sandbox/claude-desktop-store-roots`: a GC
after a rebuild leaves a running sandbox alone. The next launch replaces the
root and logging out removes it.

A `systemd --user` in the sandbox keeps its store in check:
`claude-desktop-store-gc` collects it after the launcher has moved its GC root
(on every rebuild that changes the sandbox), and otherwise at
`storeGc.frequency`, weekly by default, caught up at the next start when the
sandbox wasn't running. It refuses to run outside the sandbox.
`storeGc.frequency` takes an `OnCalendar=` spec (systemd.time(7)), which the
build checks, or `null` to leave the timer out; the GC still runs after a
rebuild.

The app runs as the scope `claude-desktop.scope` of that `systemd --user`,
which needs the cgroup2 of the host mounted with `nsdelegate`, as systemd
mounts it. A later cgroup2 mount without the option in the host cgroup
namespace clears it for the whole machine: the `mount-cgroup` init container
of Cilium does. The launcher then refuses to start and says why. As root,
`mount -o remount,nsdelegate,memory_recursiveprot,memory_hugetlb_accounting /sys/fs/cgroup`
restores the options until the next such mount; for Cilium, set
`cgroup.autoMount.enabled=false` and `cgroup.hostRoot=/sys/fs/cgroup` in its
Helm values. Then start the app again.

Each launcher logs to the journald namespace
`journalctl --namespace=claude-desktop[-<name>]`: the launcher, the
permissions broker, subid-broker and the D-Bus proxy (its refusals:
`-t dbus-proxy -p warning`). The journal of the sandbox is
`permissions.journal`:

- `host`, the default: the namespace
  `--namespace=claude-desktop[-<name>]_sandbox` of the host, for what runs in
  the sandbox. The sandbox reads both namespaces and writes only to its own.
  journald of the host puts the hostname, machine id and boot id of the host
  in every entry, which the sandbox reads.
- `sandbox`: a journald in the sandbox, the unit `claude-desktop-journald` of
  the `systemd --user` there, keeps the journal in `journal/` of the state dir,
  so it lasts across restarts. The sandbox writes those files as it likes;
  nothing on the host reads them, and `journalctl --directory` there parses
  what the sandbox wrote. The sandbox reads no journal of the host.
- `volatile`: as `sandbox`, with the journal in the `/run` of the sandbox,
  gone when the sandbox ends.

The output of the app, stdout and stderr in one stream, goes to that journal
as `-t claude-desktop[-<name>]` from its first line. The launcher reads it
from there, for the ready line and the failure screen, through a `journalctl
--follow` in the sandbox, bounded to the lines after a cursor taken before the
app starts: a ready line from an earlier run doesn't count. Any process of the
sandbox can write lines in the name of the app or kill that `journalctl`, as
it can write to the stdout of the app or kill the app; the launcher logs none
of what it reads. The journald inside has no rate limit, so it
drops no line of the app. With `host` the namespace of the host has the
default limit of journald, 10000 lines in 30 s for the whole sandbox, scaled
up with the free space of the disk: a sandbox that logs more before the app
is up can push the ready line out, and the splash then stays until the app
ends.

The journald of `sandbox` and `volatile` keeps at most 512 MiB in the state
dir and 64 MiB in `/run` of the sandbox, by
`files."/etc/systemd/journald.conf.d/size.conf"`, which a config replaces by
that path (`.text` or `.source`, journald.conf(5)).
