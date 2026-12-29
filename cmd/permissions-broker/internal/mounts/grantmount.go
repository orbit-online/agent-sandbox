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

// GrantMount is the tree of a grant, found by mount id: the sandbox can rename the grant directory in M1
// (models/README.md, Attacker 6)
type GrantMount struct {
	tree   *os.File
	mounts []treeMount
}

// One mount of the tree; fd is nil where the daemon couldn't open its root
type treeMount struct {
	id        uint64
	group     string
	dev, root string
	fd        *os.File
	srcDev    uint64 // as stat gives it
	sbDev     uint64 // of the superblock, as mountinfo and maps give it; on btrfs stat gives that of the subvolume
}

func GrantMountOf(s Sandbox, tree *os.File) (*GrantMount, error) {
	id, err := mountID(int(tree.Fd()))
	if err != nil {
		return nil, fmt.Errorf("The grant's mount id: %w", err)
	}
	lines, err := s.Mountinfo()
	if err != nil {
		return nil, fmt.Errorf("The sandbox's mounts: %w", err)
	}
	top := slices.IndexFunc(lines, func(l mountinfo.Line) bool { return l.ID == id && !l.Cut })
	if top < 0 {
		return nil, fmt.Errorf("The grant's mount (%d) isn't in the sandbox's mount namespace", id)
	}
	m := &GrantMount{tree: tree}
	// Nothing in the sandbox mounts in M1 (S2), so what is below the grant there is of its tree
	for _, l := range lines {
		rel, below := strings.CutPrefix(l.Point, lines[top].Point+"/")
		if l.ID != id && (l.Cut || !below) {
			continue
		}
		t := treeMount{id: l.ID, dev: l.Dev, root: l.Root, sbDev: parseDev(l.Dev), fd: tree}
		if l.ID != id {
			t.fd = openBelow(tree, rel, l.ID)
		}
		for _, o := range l.Optional {
			if g, ok := strings.CutPrefix(o, "shared:"); ok {
				t.group = g
			}
		}
		var st unix.Stat_t
		if t.fd != nil && unix.Fstat(int(t.fd.Fd()), &st) == nil {
			t.srcDev = st.Dev
		}
		m.mounts = append(m.mounts, t)
	}
	return m, nil
}

// openBelow opens the root of the mount id at rel beneath tree; nil where a mount hides it
func openBelow(tree *os.File, rel string, id uint64) *os.File {
	fd, err := unix.Openat2(int(tree.Fd()), rel, &unix.OpenHow{Flags: unix.O_PATH | unix.O_NOFOLLOW | unix.O_CLOEXEC,
		Resolve: unix.RESOLVE_BENEATH | unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_NO_MAGICLINKS})
	if err != nil {
		return nil
	}
	if at, err := mountID(fd); err != nil || at != id {
		unix.Close(fd)
		return nil
	}
	return os.NewFile(uintptr(fd), rel)
}

func mountID(fd int) (uint64, error) {
	var stx unix.Statx_t
	if err := unix.Statx(fd, "", unix.AT_EMPTY_PATH, unix.STATX_MNT_ID, &stx); err != nil || stx.Mask&unix.STATX_MNT_ID == 0 {
		return 0, fmt.Errorf("Getting a mount id: %v", err)
	}
	return stx.Mnt_id, nil
}

func (m *GrantMount) Close() error {
	for _, t := range m.mounts {
		if t.fd != nil && t.fd != m.tree {
			t.fd.Close()
		}
	}
	return m.tree.Close()
}

func (m *GrantMount) has(id uint64) bool {
	return slices.ContainsFunc(m.mounts, func(t treeMount) bool { return t.id == id })
}

func (m *GrantMount) onDev(dev string) bool {
	return slices.ContainsFunc(m.mounts, func(t treeMount) bool { return t.dev == dev })
}

// Only by the peer group of a mount of the same filesystem: the id of a group is free once the grant is unmounted,
// and the next shared mount made anywhere gets it
func (m *GrantMount) copyOf(l mountinfo.Line) bool {
	return slices.ContainsFunc(m.mounts, func(t treeMount) bool {
		return t.dev == l.Dev && (t.group != "" && slices.ContainsFunc(l.Optional, func(o string) bool {
			return o == "shared:"+t.group || o == "master:"+t.group
		}) || mountinfo.MountsOf([]mountinfo.Line{l}, t.dev, t.root))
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
