package main

import (
	"errors"
	"fmt"
	"log/slog"
	"net/netip"
	"os"
	"path/filepath"

	"github.com/cilium/ebpf"
	"github.com/cilium/ebpf/link"
	"github.com/orbit-online/agent-sandbox/internal/uplink"
	"golang.org/x/sys/unix"
)

// The path of the compiled netkit.bpf.c, set by the Nix package with -X
var object string

var (
	attachments = map[string]ebpf.AttachType{"peer": ebpf.AttachNetkitPeer, "primary": ebpf.AttachNetkitPrimary}
	pinnedMaps  = []string{uplink.SandboxMap, "ports", "flows"}
)

var protocols = map[string]uint8{"tcp": unix.IPPROTO_TCP, "udp": unix.IPPROTO_UDP}

// The pins keep the programs attached after this process ends
func attach(dir string, sb uplink.Sandbox, mdns, hostOnly bool) error {
	spec, err := ebpf.LoadCollectionSpec(object)
	if err != nil {
		return fmt.Errorf("Reading %s: %w", object, err)
	}
	// The size of the pinned map that replaces it
	spec.Maps["uplinks"].MaxEntries = uplink.MaxUplinks
	if hostOnly {
		if err := spec.Variables["host_only"].Set(uint8(1)); err != nil {
			return fmt.Errorf("Setting host_only: %w", err)
		}
	}
	if mdns {
		if err := spec.Variables["mdns"].Set(uint8(1)); err != nil {
			return fmt.Errorf("Setting mdns: %w", err)
		}
	}
	replace := map[string]*ebpf.Map{}
	for name, path := range map[string]string{"uplinks": uplink.UplinksMap, "gateways": uplink.GatewaysMap} {
		m, err := ebpf.LoadPinnedMap(path, &ebpf.LoadPinOptions{ReadOnly: true})
		if err != nil {
			return fmt.Errorf("Opening %s (is sandbox-uplink running?): %w", path, err)
		}
		defer m.Close()
		replace[name] = m
	}
	coll, err := ebpf.NewCollectionWithOptions(spec, ebpf.CollectionOptions{MapReplacements: replace})
	if err != nil {
		var ve *ebpf.VerifierError
		if errors.As(err, &ve) {
			slog.Error("Verifier", "log", fmt.Sprintf("%+v", ve))
		}
		return fmt.Errorf("Loading %s: %w", object, err)
	}
	defer coll.Close()
	// Before the dir: a pinned sandbox map names a primary, which sandbox-uplink removes the dir after
	if err := coll.Maps[uplink.SandboxMap].Put(uint32(0), sb); err != nil {
		return fmt.Errorf("Describing the sandbox: %w", err)
	}
	if err := os.Mkdir(dir, 0); err != nil {
		return fmt.Errorf("Creating %s: %w", dir, err)
	}
	// The group, sandbox-uplink, removes it once the primary is gone
	if err := os.Chmod(dir, 0o770); err != nil {
		return fmt.Errorf("Opening %s to its group: %w", dir, err)
	}
	for _, m := range pinnedMaps {
		if err := coll.Maps[m].Pin(filepath.Join(dir, m)); err != nil {
			return fmt.Errorf("Pinning %s: %w", m, err)
		}
	}
	if err := os.Chmod(filepath.Join(dir, uplink.SandboxMap), 0o640); err != nil {
		return fmt.Errorf("Opening the sandbox map to its group: %w", err)
	}
	for prog, at := range attachments {
		l, err := link.AttachNetkit(link.NetkitOptions{Interface: int(sb.Primary), Program: coll.Programs[prog], Attach: at})
		if err != nil {
			return fmt.Errorf("Attaching %s: %w", prog, err)
		}
		defer l.Close()
		if err := l.Pin(filepath.Join(dir, prog)); err != nil {
			return fmt.Errorf("Pinning %s: %w", prog, err)
		}
	}
	return nil
}

func registered(reg *ebpf.Map) (map[netip.Addr]bool, error) {
	m := map[netip.Addr]bool{}
	var k [16]byte
	var v uint32
	it := reg.Iterate()
	for it.Next(&k, &v) {
		m[netip.AddrFrom16(k).Unmap()] = true
	}
	if err := it.Err(); err != nil {
		return nil, fmt.Errorf("Reading %s: %w", uplink.SandboxesMap, err)
	}
	return m, nil
}

func register(reg *ebpf.Map, sb uplink.Sandbox, mdns bool) error {
	for _, k := range [][16]byte{sb.V4, sb.V6} {
		if err := reg.Update(k, sb.Primary, ebpf.UpdateNoExist); err != nil {
			return fmt.Errorf("Registering %v: %w", netip.AddrFrom16(k).Unmap(), err)
		}
	}
	if !mdns {
		return nil
	}
	return withMdns(func(m *ebpf.Map) error { return m.Put(sb.Primary, uint8(1)) })
}

func withMdns(f func(*ebpf.Map) error) error {
	m, err := ebpf.LoadPinnedMap(uplink.MdnsMap, nil)
	if err != nil {
		return fmt.Errorf("Opening %s (is sandbox-uplink running?): %w", uplink.MdnsMap, err)
	}
	defer m.Close()
	if err := f(m); err != nil {
		return fmt.Errorf("Updating %s: %w", uplink.MdnsMap, err)
	}
	return nil
}

// Removing the pins detaches the programs: a primary still there then drops everything at both ends
func remove(reg *ebpf.Map, dir string) error {
	sb, err := uplink.ReadSandbox(dir)
	if errors.Is(err, os.ErrNotExist) {
		return removePins(dir)
	}
	if err != nil {
		return fmt.Errorf("Reading %s: %w", dir, err)
	}
	err = withMdns(func(m *ebpf.Map) error {
		if err := m.Delete(sb.Primary); err != nil && !errors.Is(err, ebpf.ErrKeyNotExist) {
			return err
		}
		return nil
	})
	if err != nil {
		return err
	}
	for _, k := range [][16]byte{sb.V4, sb.V6} {
		var v uint32
		if reg.Lookup(k, &v) == nil && v == sb.Primary {
			if err := reg.Delete(k); err != nil && !errors.Is(err, ebpf.ErrKeyNotExist) {
				return fmt.Errorf("Unregistering %v: %w", netip.AddrFrom16(k).Unmap(), err)
			}
		}
	}
	return removePins(dir)
}

func removePins(dir string) error {
	if err := os.RemoveAll(dir); err != nil {
		return fmt.Errorf("Removing %s: %w", dir, err)
	}
	return nil
}

func grant(dir, proto string, port uint16, on bool) error {
	key := uint32(protocols[proto])<<16 | uint32(port)
	ports, err := ebpf.LoadPinnedMap(filepath.Join(dir, "ports"), nil)
	if err != nil {
		return fmt.Errorf("Opening the ports of %s (does the sandbox run?): %w", dir, err)
	}
	defer ports.Close()
	if on {
		if err := ports.Put(key, uint8(1)); err != nil {
			return fmt.Errorf("Granting %s port %d: %w", proto, port, err)
		}
		return nil
	}
	if err := ports.Delete(key); err != nil && !errors.Is(err, ebpf.ErrKeyNotExist) {
		return fmt.Errorf("Revoking %s port %d: %w", proto, port, err)
	}
	return clearFlows(dir, func(f flow, _ [16]byte) bool { return f.Proto == protocols[proto] && f.Port == port })
}

// Mirrors struct flow of the programs. The value, struct seen, is 16 bytes
type flow struct {
	Host           [16]byte
	Port, HostPort uint16
	Proto          uint8
	_              [3]uint8
}

// Called once the grant is gone, so no flow comes back
func clearFlows(dir string, drop func(flow, [16]byte) bool) error {
	flows, err := ebpf.LoadPinnedMap(filepath.Join(dir, "flows"), nil)
	if err != nil {
		return fmt.Errorf("Opening the flows of %s: %w", dir, err)
	}
	defer flows.Close()
	if err := uplink.DeleteIf(flows, drop); err != nil {
		return fmt.Errorf("Deleting the flows of %s: %w", dir, err)
	}
	return nil
}

func printAddr(dir string) error {
	sb, err := uplink.ReadSandbox(dir)
	if err != nil {
		return fmt.Errorf("Reading %s (does the sandbox run?): %w", dir, err)
	}
	fmt.Println(netip.AddrFrom16(sb.V4).Unmap(), netip.AddrFrom16(sb.V6))
	return nil
}

// For the launcher, which picks DNS servers by the uplinks and can't read the map itself
func printUplinks() error {
	m, err := ebpf.LoadPinnedMap(uplink.GatewaysMap, &ebpf.LoadPinOptions{ReadOnly: true})
	if err != nil {
		return fmt.Errorf("Opening %s (is sandbox-uplink running?): %w", uplink.GatewaysMap, err)
	}
	defer m.Close()
	var gws [2]uplink.Gateway
	for i := range gws {
		if err := m.Lookup(uint32(i), &gws[i]); err != nil {
			return fmt.Errorf("Reading %s: %w", uplink.GatewaysMap, err)
		}
	}
	fmt.Println(gws[0].Ifindex, gws[1].Ifindex)
	return nil
}

// Revoke the ports first so new flows cannot repopulate the map during cleanup.
func revokeAll(dir string) error {
	ports, err := ebpf.LoadPinnedMap(filepath.Join(dir, "ports"), nil)
	if err != nil {
		return fmt.Errorf("Opening the ports of %s (does the sandbox run?): %w", dir, err)
	}
	defer ports.Close()
	if err := uplink.DeleteIf(ports, func(uint32, uint8) bool { return true }); err != nil {
		return fmt.Errorf("Clearing the ports of %s: %w", dir, err)
	}
	return clearFlows(dir, func(flow, [16]byte) bool { return true })
}
