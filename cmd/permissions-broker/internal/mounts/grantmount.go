package mounts

import (
	"fmt"
	"os"
	"slices"
	"strconv"
	"strings"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mountinfo"
	"golang.org/x/sys/unix"
)

// GrantMount is found by mount id: the sandbox can rename the grant directory in M1 (models/README.md, Attacker 6)
type GrantMount struct {
	id        uint64
	group     string
	dev, root string
	tree      *os.File
	srcDev    uint64 // as stat gives it
	sbDev     uint64 // of the superblock, as mountinfo and maps give it; on btrfs stat gives that of the subvolume
}

func GrantMountOf(s Sandbox, tree *os.File) (*GrantMount, error) {
	var stx unix.Statx_t
	if err := unix.Statx(int(tree.Fd()), "", unix.AT_EMPTY_PATH, unix.STATX_MNT_ID, &stx); err != nil ||
		stx.Mask&unix.STATX_MNT_ID == 0 {
		return nil, fmt.Errorf("The grant's mount id: %v", err)
	}
	var st unix.Stat_t
	if err := unix.Fstat(int(tree.Fd()), &st); err != nil {
		return nil, err
	}
	lines, err := s.Mountinfo()
	if err != nil {
		return nil, fmt.Errorf("The sandbox's mounts: %w", err)
	}
	for _, l := range lines {
		if l.ID == stx.Mnt_id && !l.Cut {
			m := &GrantMount{id: l.ID, dev: l.Dev, root: l.Root, tree: tree, srcDev: st.Dev, sbDev: parseDev(l.Dev)}
			for _, o := range l.Optional {
				if g, ok := strings.CutPrefix(o, "shared:"); ok {
					m.group = g
				}
			}
			return m, nil
		}
	}
	return nil, fmt.Errorf("The grant's mount (%d) isn't in the sandbox's mount namespace", stx.Mnt_id)
}

func (m *GrantMount) Close() error { return m.tree.Close() }

// Only for a mount of the filesystem of the grant: the id of its peer group is free once the grant is unmounted, and
// the next shared mount made anywhere gets it
func (m *GrantMount) copyOf(l mountinfo.Line) bool {
	if l.ID == m.id {
		return true
	}
	return m.group != "" && slices.ContainsFunc(l.Optional, func(o string) bool {
		return o == "shared:"+m.group || o == "master:"+m.group
	})
}

func IsShared(s Sandbox, dir string) bool {
	lines, err := s.Mountinfo()
	if err != nil {
		return false
	}
	for _, l := range lines {
		if l.Point == dir && slices.ContainsFunc(l.Optional, func(o string) bool { return strings.HasPrefix(o, "shared:") }) {
			return true
		}
	}
	return false
}

func parseDev(s string) uint64 {
	major, minor, _ := strings.Cut(s, ":")
	maj, _ := strconv.ParseUint(major, 10, 32)
	mn, _ := strconv.ParseUint(minor, 10, 32)
	return unix.Mkdev(uint32(maj), uint32(mn))
}
