package main

import (
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/cilium/ebpf"
	"github.com/docopt/docopt-go"
	"github.com/orbit-online/agent-sandbox/internal/caller"
	"github.com/orbit-online/agent-sandbox/internal/journal"
	"github.com/orbit-online/agent-sandbox/internal/uplink"
	"github.com/vishvananda/netlink"
	"golang.org/x/sys/unix"
)

const usage = `netns-netkit - Connect a user-owned network namespace to the network through a netkit pair

Usage:
  netns-netkit up --name=<name> [(--mdns | --host-only)] <pid>
  netns-netkit down --name=<name>
  netns-netkit addr --name=<name>
  netns-netkit uplinks
  netns-netkit grant --name=<name> (tcp|udp) <port>
  netns-netkit revoke --name=<name> (--all | (tcp|udp) <port>)

up creates eth0 in the network namespace of <pid>, the peer of a netkit pair
whose primary stays in the host netns, and prints the addresses of the sandbox
(an IPv4 /32 and an IPv6 /128 from the blocks of sandbox-uplink, by a hash of
the uid of the caller and <name>), for the caller to put on eth0. Programs on
the pair let the sandbox reach the network through the einat uplinks alone,
and only processes of the caller on the host reach the ports granted. <pid>
must belong to the caller, and its network namespace to a user namespace below
that of the caller, through a child of it that the caller owns: owning that
child, the caller holds every capability over the network namespace,
cap_net_admin included. What an earlier sandbox of <name> left goes first.
With --mdns, the mDNS queries of the sandbox go out of the uplink with the
default route, from the address of that uplink and port 5353, and the mDNS
responses from the LAN come in.

down deletes the pair of <name> (gone with the network namespace already,
unless the sandbox still runs), its registration and its pins. addr prints the
addresses of the running sandbox of <name>, as up did. uplinks prints the
ifindexes of the einat uplinks with the default route of IPv4 and of IPv6, 0
for none, as sandbox-uplink publishes them. grant lets the host reach a port
of the sandbox over TCP or UDP; over UDP the sandbox answers only a host
client with a connected socket (an unconnected sendto gets nothing). revoke
ends that and the connections made under it, or with --all every grant and
connection.

Options:
  --name=<name>  The name of the sandbox, <app>[-<launcher>]: claude-desktop
                 for Claude Desktop's default launcher
  --all          Every port granted
  --host-only    Only allow connections from the host to granted ports
  --mdns         Copy mDNS queries out and responses in
`

func main() {
	journal.Setup()
	opts, err := docopt.ParseDoc(usage)
	if err != nil {
		slog.Error("Parsing arguments", "err", err)
		os.Exit(2)
	}
	if err := run(opts); err != nil {
		slog.Error(err.Error())
		os.Exit(1)
	}
}

func run(opts docopt.Opts) error {
	name, _ := opts.String("--name")
	if opts["uplinks"] != true && !caller.SandboxName.MatchString(name) {
		return fmt.Errorf("Sandbox name %q is not %s", name, caller.SandboxNameRule)
	}
	grants := opts["grant"] == true || opts["revoke"] == true
	all := opts["--all"] == true
	var port uint64
	if grants && !all {
		var err error
		port, err = strconv.ParseUint(opts["<port>"].(string), 10, 16)
		if err != nil || port == 0 {
			return fmt.Errorf("Port %q is not 1 to 65535", opts["<port>"])
		}
	}
	if err := caller.Human(); err != nil {
		return err
	}
	if opts["uplinks"] == true {
		return printUplinks()
	}
	uid := unix.Getuid()
	dir := uplink.SandboxDir(uid, name)
	if opts["addr"] == true {
		return printAddr(dir)
	}
	if all {
		return revokeAll(dir)
	}
	if grants {
		proto := "udp"
		if opts["tcp"] == true {
			proto = "tcp"
		}
		return grant(dir, proto, uint16(port), opts["grant"] == true)
	}
	reg, err := ebpf.LoadPinnedMap(uplink.SandboxesMap, nil)
	if err != nil {
		return fmt.Errorf("Opening %s (is sandbox-uplink running?): %w", uplink.SandboxesMap, err)
	}
	defer reg.Close()
	primary := primaryName(uplink.PrimaryPrefix, uid, name)
	if opts["down"] == true {
		if err := delPrimary(primary); err != nil {
			return err
		}
		return remove(reg, dir)
	}
	pid, err := strconv.Atoi(opts["<pid>"].(string))
	if err != nil {
		return fmt.Errorf("Parsing <pid>: %w", err)
	}
	return up(reg, uid, pid, name, primary, dir, opts["--mdns"] == true, opts["--host-only"] == true)
}

func up(reg *ebpf.Map, uid, pid int, name, primary, dir string, mdns, hostOnly bool) (err error) {
	netnsFd, err := caller.OpenNetns(pid, uid, "/proc/self/ns/user")
	if err != nil {
		return err
	}
	defer unix.Close(netnsFd)
	// The primary can outlive the netns while the kernel tears it down. It belongs to the caller, by the uid in its name
	if err := delPrimary(primary); err != nil {
		return err
	}
	if err := remove(reg, dir); err != nil {
		return err
	}
	// Counted and registered under the lock of the uid, so two ups of one uid at once can't both pass the limit, and
	// a stopped up holds back only its own user
	unlock, err := lock(uplink.PinDir, uid)
	if err != nil {
		return err
	}
	defer unlock()
	links, err := netlink.LinkList()
	if err != nil {
		return fmt.Errorf("Listing the devices: %w", err)
	}
	var names []string
	for _, l := range links {
		names = append(names, l.Attrs().Name)
	}
	n, err := sandboxCount(uplink.PinDir, uid, names)
	if err != nil {
		return err
	}
	if n >= uplink.MaxSandboxesPerUID {
		return fmt.Errorf("Uid %d runs %d sandboxes already, the most netns-netkit sets up for one user", uid, n)
	}
	v4, v6, err := addresses(reg, uid, name)
	if err != nil {
		return err
	}
	link, err := addPair(primary, netnsFd)
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			netlink.LinkDel(link)
			remove(reg, dir)
		}
	}()
	if err := routePair(link, v4, v6); err != nil {
		return err
	}
	sb := uplink.Sandbox{V4: v4.As16(), V6: v6.As16(), Primary: uint32(link.Attrs().Index), UID: uint32(uid)}
	if err := attach(dir, sb, mdns, hostOnly); err != nil {
		return err
	}
	// A stale einat binding may name this address. Without a registration post drops it.
	if !hostOnly {
		if err := register(reg, sb, mdns); err != nil {
			return err
		}
	}
	slog.Info("Up", "primary", primary, "ipv4", v4, "ipv6", v6)
	fmt.Println(v4, v6)
	return nil
}

// A dir, as bpffs holds no files
func lock(pinDir string, uid int) (func(), error) {
	dir := filepath.Join(pinDir, "lock-"+strconv.Itoa(uid))
	if err := os.Mkdir(dir, 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
		return nil, fmt.Errorf("Creating %s: %w", dir, err)
	}
	fd, err := unix.Open(dir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("Opening %s: %w", dir, err)
	}
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil || st.Uid != uint32(uid) {
		unix.Close(fd)
		return nil, fmt.Errorf("%s is not a dir of uid %d: %v", dir, uid, err)
	}
	if err := unix.Flock(fd, unix.LOCK_EX); err != nil {
		unix.Close(fd)
		return nil, fmt.Errorf("Locking %s: %w", dir, err)
	}
	return func() { unix.Close(fd) }, nil
}

// sandboxCount also counts the primaries of uid without a dir (an up killed before it pinned), which sandbox-uplink
// deletes after a while
func sandboxCount(pinDir string, uid int, devices []string) (int, error) {
	entries, err := os.ReadDir(pinDir)
	if err != nil {
		return 0, fmt.Errorf("Listing the sandboxes: %w", err)
	}
	id, primaries := strconv.Itoa(uid)+"-", map[string]bool{}
	for _, e := range entries {
		if name, ok := strings.CutPrefix(e.Name(), id); e.IsDir() && ok {
			primaries[primaryName(uplink.PrimaryPrefix, uid, name)] = true
		}
	}
	// As primaryName has it, at most 12 bytes for a 32-bit uid
	prefix := uplink.PrimaryPrefix + strconv.FormatInt(int64(uid), 36) + "-"
	for _, d := range devices {
		if strings.HasPrefix(d, prefix) {
			primaries[d] = true
		}
	}
	return len(primaries), nil
}

func delPrimary(name string) error {
	l, err := netlink.LinkByName(name)
	var nf netlink.LinkNotFoundError
	if errors.As(err, &nf) {
		return nil
	}
	if err == nil {
		err = netlink.LinkDel(l)
	}
	if err != nil && !errors.Is(err, unix.ENODEV) {
		return fmt.Errorf("Deleting %s: %w", name, err)
	}
	return nil
}

func addresses(reg *ebpf.Map, uid int, name string) (netip.Addr, netip.Addr, error) {
	v6Block, err := uplink.ULABlock()
	if err != nil {
		return netip.Addr{}, netip.Addr{}, err
	}
	taken, err := hostAddrs()
	if err != nil {
		return netip.Addr{}, netip.Addr{}, err
	}
	others, err := registered(reg)
	if err != nil {
		return netip.Addr{}, netip.Addr{}, err
	}
	isTaken := func(a netip.Addr) bool { return taken[a] || others[a] }
	s := seed(uid, name)
	v4, err := pick(uplink.V4Block, s, isTaken)
	if err != nil {
		return netip.Addr{}, netip.Addr{}, err
	}
	v6, err := pick(v6Block, s, isTaken)
	return v4, v6, err
}
