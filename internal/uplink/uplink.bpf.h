// SPDX-License-Identifier: MIT OR GPL-2.0-only
// Shared by the programs of netns-netkit and sandbox-uplink. Both load with CAP_BPF and CAP_NET_ADMIN alone, and without
// CAP_PERFMON the verifier refuses pointer arithmetic with a variable offset into packet data: each header length is
// handled apart, or the data is read through helpers.
#pragma once

#define MDNS_PORT 5353
// Set by pre on the mDNS responses it copies to the primaries, for the `primary` program
#define MDNS_MARK 0x5a6d0002

// In network order, IPv4 mapped into ::ffff:0:0/96, as netip.Addr.As16 has it
struct addr {
	union {
		__u8 b[16];
		__be32 w[4];
	};
};

// Mirrors uplink.Gateway
struct gateway {
	__u32 ifindex;
	struct addr gw, src;
	__u8 mac[6], pad[2];
};
