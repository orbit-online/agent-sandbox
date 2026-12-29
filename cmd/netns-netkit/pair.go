package main

import (
	"fmt"
	"net"
	"net/netip"

	"github.com/orbit-online/agent-sandbox/internal/uplink"
	"github.com/vishvananda/netlink"
	"github.com/vishvananda/netlink/nl"
)

// Both ends drop while no program is attached (NETKIT_POLICY_BLACKHOLE is NETKIT_DROP in the kernel). The primary
// scrubs nothing: its program reads the mark of mDNS copies and clears mark and priority itself
func addPair(primary string, netnsFd int) (netlink.Link, error) {
	nk := &netlink.Netkit{
		LinkAttrs:  netlink.LinkAttrs{Name: primary},
		Mode:       netlink.NETKIT_MODE_L3,
		Policy:     netlink.NETKIT_POLICY_BLACKHOLE,
		PeerPolicy: netlink.NETKIT_POLICY_BLACKHOLE,
		Scrub:      netlink.NETKIT_SCRUB_NONE,
		PeerScrub:  netlink.NETKIT_SCRUB_DEFAULT,
	}
	nk.SetPeerAttrs(&netlink.LinkAttrs{Name: "eth0", Namespace: netlink.NsFd(netnsFd)})
	if err := netlink.LinkAdd(nk); err != nil {
		return nil, fmt.Errorf("Creating the netkit pair %s: %w", primary, err)
	}
	link, err := netlink.LinkByName(primary)
	if err != nil {
		return nil, fmt.Errorf("Finding %s: %w", primary, err)
	}
	// No IPv6 link-local address while still down, so device auto-detection (of Cilium) takes no primary for a NIC
	if err := netlink.LinkSetIP6AddrGenMode(link, nl.IN6_ADDR_GEN_MODE_NONE); err != nil {
		netlink.LinkDel(link)
		return nil, fmt.Errorf("Turning IPv6 address generation off on %s: %w", primary, err)
	}
	return link, nil
}

// The host needs the routes to reach a granted port and to take the replies past rp_filter. Forwarding goes on for the
// primary alone
func routePair(link netlink.Link, addrs ...netip.Addr) error {
	// Up first: IPv4 refuses a route through a device that's down
	if err := netlink.LinkSetUp(link); err != nil {
		return fmt.Errorf("Setting %s up: %w", link.Attrs().Name, err)
	}
	for _, a := range addrs {
		dst := netip.PrefixFrom(a, a.BitLen())
		r := &netlink.Route{LinkIndex: link.Attrs().Index, Dst: prefixNet(dst), Scope: netlink.SCOPE_LINK}
		if err := netlink.RouteAdd(r); err != nil {
			return fmt.Errorf("Routing %v to %s: %w", dst, link.Attrs().Name, err)
		}
	}
	_, err := uplink.Forward(link.Attrs().Name)
	return err
}

func prefixNet(p netip.Prefix) *net.IPNet {
	return &net.IPNet{IP: p.Addr().AsSlice(), Mask: net.CIDRMask(p.Bits(), p.Addr().BitLen())}
}

// With host routes: a primary that an up killed before it pinned keeps its routes until sandbox-uplink deletes it
func hostAddrs() (map[netip.Addr]bool, error) {
	addrs, err := netlink.AddrList(nil, netlink.FAMILY_ALL)
	if err != nil {
		return nil, fmt.Errorf("Listing the host addresses: %w", err)
	}
	routes, err := netlink.RouteList(nil, netlink.FAMILY_ALL)
	if err != nil {
		return nil, fmt.Errorf("Listing the host routes: %w", err)
	}
	m := map[netip.Addr]bool{}
	for _, a := range addrs {
		if ip, ok := netip.AddrFromSlice(a.IP); ok {
			m[ip.Unmap()] = true
		}
	}
	for _, a := range hostRoutes(routes) {
		m[a] = true
	}
	return m, nil
}

func hostRoutes(routes []netlink.Route) []netip.Addr {
	var as []netip.Addr
	for _, r := range routes {
		if r.Dst == nil {
			continue
		}
		ones, bits := r.Dst.Mask.Size()
		if ip, ok := netip.AddrFromSlice(r.Dst.IP); ok && bits > 0 && ones == bits {
			as = append(as, ip.Unmap())
		}
	}
	return as
}
