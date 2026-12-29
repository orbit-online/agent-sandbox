// Package uplink is the contract between netns-netkit, which joins a sandbox to the network, and sandbox-uplink, which
// keeps its programs around einat on the uplinks.
//
// Every map and link is pinned in PinDir, a bpffs of user and group sandbox-uplink, mode 1770, which netns-netkit
// reaches through its setgid wrapper. kernel.unprivileged_bpf_disabled stops only the creation of BPF objects: the
// mode of a pin and of PinDir decides who opens it, so no pin here has world access. The group writes SandboxesMap
// and MdnsMap and only reads UplinksMap and GatewaysMap.
//
// Unless --host-only, netns-netkit up registers both addresses of a sandbox, an IPv4 /32 from V4Block and an IPv6 /128 from ULABlock,
// against the ifindex of the netkit primary, and with --mdns that ifindex in MdnsMap. The uplink programs drop an
// unregistered destination in the blocks. netns-netkit down removes the registration, the mdns entry and SandboxDir.
// After every round sandbox-uplink removes what a crashed launcher left: registrations, mdns entries and dirs whose
// primary is gone, and primaries no dir names for longer than a grace period.
package uplink

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"strings"

	"github.com/cilium/ebpf"
)

const (
	PinDir = "/run/sandbox-uplink"
	// The registration map: an address (16 bytes, As16) -> the ifindex of the netkit primary (uint32, host byte order)
	SandboxesMap = PinDir + "/sandboxes"
	// ifindex (uint32) -> 1 (uint8). netns-netkit sets MaxUplinks on the map of its programs, which this one replaces
	UplinksMap = PinDir + "/uplinks"
	MaxUplinks = 64
	// Per family (0 IPv4, 1 IPv6) the einat uplink with the default route of the main table, a Gateway: where the
	// `peer` programs send what the host routes through another device
	GatewaysMap = PinDir + "/gateways"
	// The netkit primaries of the sandboxes that take mDNS responses: ifindex (uint32) -> 1 (uint8)
	MdnsMap = PinDir + "/mdns"
	// The NixOS module keeps dhcpcd and NetworkManager off these names
	PrimaryPrefix = "sbx-"
	// Holds the Sandbox of its SandboxDir, readable by group sandbox-uplink, so sandbox-uplink finds the sandboxes
	// that are gone
	SandboxMap = "sandbox"
	// Per uid, so no user fills the registration map (two entries a sandbox) for the others
	MaxSandboxesPerUID = 16
)

// SandboxDir is where netns-netkit pins the programs and maps of a sandbox
func SandboxDir(uid int, name string) string {
	return fmt.Sprintf("%s/%d-%s", PinDir, uid, name)
}

// Gateway is struct gateway of the programs. Ifindex 0: no default route. Addr zero: a default route without a
// gateway. Src and MAC are what mDNS queries leave the uplink with: its first IPv4 address or its IPv6 link-local one,
// zero for none
type Gateway struct {
	Ifindex   uint32
	Addr, Src [16]byte
	MAC       [6]byte
	_         [2]byte
}

// Sandbox is struct sandbox of the netns-netkit programs. Only processes of UID reach its granted ports
type Sandbox struct {
	V4, V6       [16]byte
	Primary, UID uint32
}

// RFC 3927 link-local, clear of the blocks clouds and Kubernetes use
var V4Block = netip.MustParsePrefix("169.254.100.0/22")

// Keyed by the machine ID, as machine-id(5) asks of an application-specific ID
var appID, _ = hex.DecodeString("0840b57391704da6960f221fb40de13b")

// ULABlock is a /48 of this machine (RFC 4193). Narrow, so the ULA prefix of a LAN stays with the host
func ULABlock() (netip.Prefix, error) {
	id, err := os.ReadFile("/etc/machine-id")
	if err != nil {
		return netip.Prefix{}, fmt.Errorf("Reading machine ID: %w", err)
	}
	return ulaBlock(string(id))
}

func ulaBlock(machineID string) (netip.Prefix, error) {
	id, err := hex.DecodeString(strings.TrimSpace(machineID))
	if err != nil || len(id) != 16 {
		return netip.Prefix{}, fmt.Errorf("Parsing machine ID %q: not 32 hex digits", strings.TrimSpace(machineID))
	}
	mac := hmac.New(sha256.New, id)
	mac.Write(appID)
	var a [16]byte
	a[0] = 0xfd
	copy(a[1:6], mac.Sum(nil))
	return netip.PrefixFrom(netip.AddrFrom16(a), 48), nil
}

func ReadSandbox(dir string) (Sandbox, error) {
	var sb Sandbox
	m, err := ebpf.LoadPinnedMap(filepath.Join(dir, SandboxMap), &ebpf.LoadPinOptions{ReadOnly: true})
	if err != nil {
		return sb, err
	}
	defer m.Close()
	return sb, m.Lookup(uint32(0), &sb)
}

// DeleteIf reads the keys first: deleting while iterating a hash map restarts the walk
func DeleteIf[K, V any](m *ebpf.Map, drop func(K, V) bool) error {
	var keys []K
	var k K
	var v V
	it := m.Iterate()
	for it.Next(&k, &v) {
		if drop(k, v) {
			keys = append(keys, k)
		}
	}
	if err := it.Err(); err != nil {
		return err
	}
	for _, k := range keys {
		if err := m.Delete(k); err != nil && !errors.Is(err, ebpf.ErrKeyNotExist) {
			return err
		}
	}
	return nil
}

// Forward returns the families it turned forwarding on for. bpf_fib_lookup in the `peer` program refuses without
// forwarding on the primary (FWD_DISABLED), and a change of all.forwarding resets it on every device
func Forward(dev string) ([]string, error) {
	var on []string
	for _, f := range []string{"ipv4", "ipv6"} {
		path := "/proc/sys/net/" + f + "/conf/" + dev + "/forwarding"
		b, err := os.ReadFile(path)
		if err != nil {
			return on, fmt.Errorf("Reading %s forwarding of %s: %w", f, dev, err)
		}
		if strings.TrimSpace(string(b)) != "0" {
			continue
		}
		if err := os.WriteFile(path, []byte("1"), 0); err != nil {
			return on, fmt.Errorf("Turning %s forwarding on for %s: %w", f, dev, err)
		}
		on = append(on, f)
	}
	return on, nil
}
