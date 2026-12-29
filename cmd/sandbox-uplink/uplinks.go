package main

import (
	"fmt"
	"log/slog"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

// Kernel and udev names fit, and a name goes into the einat TOML unescaped
var ifName = regexp.MustCompile(`^[A-Za-z0-9_.@-]{1,15}$`)

// Type 1 is ARPHRD_ETHER, whose header the programs parse. A NIC counts as the bridge or bond it is enslaved to, which
// carries its traffic. None is no error: einat idles until udev restarts it for a NIC
func uplinks(sysNet string, names []string) ([]string, error) {
	for _, n := range names {
		if !ifName.MatchString(n) {
			return nil, fmt.Errorf("Uplink name %q: not an interface name", n)
		}
	}
	if len(names) == 0 {
		entries, err := os.ReadDir(sysNet)
		if err != nil {
			return nil, fmt.Errorf("Listing network devices: %w", err)
		}
		for _, e := range entries {
			if _, err := os.Stat(filepath.Join(sysNet, e.Name(), "device")); err != nil {
				continue
			}
			typ, err := os.ReadFile(filepath.Join(sysNet, e.Name(), "type"))
			if err != nil || strings.TrimSpace(string(typ)) != "1" {
				continue
			}
			name := e.Name()
			for range 8 {
				master, err := os.Readlink(filepath.Join(sysNet, name, "master"))
				if err != nil {
					break
				}
				name = filepath.Base(master)
			}
			if !ifName.MatchString(name) {
				slog.Warn("Skipped a NIC whose name the einat config can't hold", "name", name)
				continue
			}
			names = append(names, name)
		}
	}
	if len(names) == 0 {
		slog.Warn("No uplinks: no physical Ethernet or Wi-Fi device")
	}
	names = slices.Clone(names)
	slices.Sort(names)
	return slices.Compact(names), nil
}

// The ports lie above the ephemeral range of the kernel (32768-60999) and below 64xxx listeners. Cilium NATs over
// 32768-65535, so it may rewrite a port einat chose when the two collide, which is rare.
// Link-local and ULA addresses on an uplink are never external: neither routes off the link or site. Hairpinning
// stays off, the einat default
func einatConfig(uplinks []string, v4, v6 netip.Prefix) string {
	var b strings.Builder
	b.WriteString("# Written by sandbox-uplink einat-config\n[defaults]\n" +
		"tcp_ranges = [\"61000-63999\"]\nudp_ranges = [\"61000-63999\"]\n")
	for _, u := range uplinks {
		fmt.Fprintf(&b, "\n[[interfaces]]\nif_name = %q\nnat44 = true\nnat66 = true\nsnat_internals = [%q, %q]\n",
			u, v4.String(), v6.String())
		for _, local := range []string{"fe80::/10", "fc00::/7"} {
			fmt.Fprintf(&b, "\n[[interfaces.externals]]\nmatch_address = %q\nno_snat = true\nno_hairpin = true\n", local)
		}
	}
	return b.String()
}
