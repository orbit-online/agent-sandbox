// Package attach mounts what a launcher configures into the app's mount namespace, M2, while the FHS env's bwrap holds
// its child, and then remounts the root of M2 read-only (models/launch-attach.als, L12-L16). The host runs it through
// a helper with every capability in the sandbox's user namespace U1, the parent of U2, which owns M2
package attach

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/denied"
	"github.com/orbit-online/agent-sandbox/internal/mounttree"
	"github.com/orbit-online/agent-sandbox/internal/nofollow"
)

// Mount is one mount of the list at Dest in M2: a bind of Source, a new tmpfs or a new sysfs, read-only unless RW.
// Missing says what a missing source does: the bind is left out with MissingSkip, and fails the attach otherwise, with
// MissingCreate because the launcher made it before
type Mount struct {
	Type    string `json:"type"`
	RW      bool   `json:"rw,omitempty"`
	Source  string `json:"source,omitempty"`
	Dest    string `json:"dest"`
	Missing string `json:"missing,omitempty"`
}

const (
	TypeBind  = "bind"
	TypeTmpfs = "tmpfs"
	TypeSysfs = "sysfs"
)

const (
	MissingFail   = ""
	MissingSkip   = "skip"
	MissingCreate = "create"
)

// UIDToken in a destination stands for the uid Load runs as, the user's, which the sandbox keeps as its own
const UIDToken = "{uid}"

// List is a launcher's mounts, with the rule their sources are checked against
type List struct {
	Mounts []Mount `json:"mounts"`
	denied.Rule
}

// Load reads a list, adds extra, and refuses one the helper couldn't attach as written
func Load(path string, extra ...Mount) (*List, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("Reading the mount list: %w", err)
	}
	l, err := decode(bytes.NewReader(data))
	if err == nil {
		l.Mounts = append(l.Mounts, extra...)
		for i := range l.Mounts {
			l.Mounts[i].Dest = strings.ReplaceAll(l.Mounts[i].Dest, UIDToken, strconv.Itoa(os.Getuid()))
		}
		err = l.check()
	}
	if err != nil {
		return nil, fmt.Errorf("The mount list %s: %w", path, err)
	}
	return l, nil
}

func parse(r io.Reader) (*List, error) {
	l, err := decode(r)
	if err != nil {
		return nil, err
	}
	return l, l.check()
}

func decode(r io.Reader) (*List, error) {
	var l List
	dec := json.NewDecoder(r)
	dec.DisallowUnknownFields()
	if err := dec.Decode(&l); err != nil {
		return nil, err
	}
	return &l, nil
}

func (l *List) check() error {
	clean := func(p string) bool { return filepath.IsAbs(p) && filepath.Clean(p) == p }
	dests := map[string]bool{}
	for _, m := range l.Mounts {
		if !clean(m.Dest) || m.Dest == "/" || dests[m.Dest] {
			return fmt.Errorf("%q isn't a clean absolute path below / that only one mount takes", m.Dest)
		}
		dests[m.Dest] = true
		if !slices.Contains([]string{TypeBind, TypeTmpfs, TypeSysfs}, m.Type) || (m.Type == TypeBind) != (m.Source != "") {
			return fmt.Errorf("%s: type %q with source %q", m.Dest, m.Type, m.Source)
		}
		if !slices.Contains([]string{MissingFail, MissingSkip, MissingCreate}, m.Missing) ||
			m.Type != TypeBind && m.Missing != MissingFail {
			return fmt.Errorf("%s: type %q with missing %q", m.Dest, m.Type, m.Missing)
		}
		if m.Source != "" && !clean(m.Source) {
			return fmt.Errorf("%s: source %q isn't a clean absolute path", m.Dest, m.Source)
		}
	}
	return l.Rule.Check()
}

// The binary that runs Helper when called with the argument attach. Overridden by the tests
var Executable = os.Executable

// Into attaches the list into the mount namespace mnt and remounts its root read-only after the last mount, as a helper
// in the user namespace user, the parent of the one owning mnt, with the uts namespace uts, which user owns. In the
// owner itself nsenter would have to join uts without a capability there (mounttree.Command). A sysfs shows the network
// devices of net
func (l *List) Into(user, mnt, uts, net *os.File) error {
	self, err := Executable()
	if err != nil {
		return fmt.Errorf("Finding own executable: %w", err)
	}
	data, err := json.Marshal(l)
	if err != nil {
		return err
	}
	cmd := mounttree.Command(self, user, mnt, uts, []*os.File{net}, "attach")
	cmd.Stdin = bytes.NewReader(data)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("Attaching the launcher's mounts: %s (%w)", strings.TrimSpace(string(out)), err)
	}
	return nil
}

// A test's step between making a mount point and moving the tree onto it, in M2
var beforeMove func(dest string)

// Helper is the attach helper, run with every capability in the parent of the user namespace owning M2 (fd 4), the
// sandbox's network namespace at fd 6, the list on stdin
func Helper(in io.Reader) error {
	l, err := parse(in)
	if err != nil {
		return err
	}
	// The process ends with the helper, on this thread, which alone joins M2
	runtime.LockOSThread()
	// The kernel mounts a sysfs only for a caller with CAP_SYS_ADMIN over its network namespace, and shows that
	// namespace's devices in it
	if err := unix.Setns(6, unix.CLONE_NEWNET); err != nil {
		return fmt.Errorf("Joining the sandbox's network namespace: %w (%s)", err, mounttree.Credentials())
	}
	// A mount namespace of its own, copied from the host's, to clone the sources in: open_tree clones only from the
	// caller's own
	if err := unix.Unshare(unix.CLONE_FS | unix.CLONE_NEWNS); err != nil {
		return fmt.Errorf("Unsharing a mount namespace: %w (%s)", err, mounttree.Credentials())
	}
	mounts := slices.Clone(l.Mounts)
	// DepthOrder (L12): a mount after every mount above its destination, so none lands on a mount point another hides
	slices.SortStableFunc(mounts, func(a, b Mount) int { return strings.Count(a.Dest, "/") - strings.Count(b.Dest, "/") })
	trees := make([]tree, len(mounts))
	for i, m := range mounts {
		if trees[i], err = l.clone(m); err != nil {
			return fmt.Errorf("%s: %w", m.Dest, err)
		}
	}
	if err := unix.Setns(4, unix.CLONE_NEWNS); err != nil {
		return fmt.Errorf("Joining the app's mount namespace: %w (%s)", err, mounttree.Credentials())
	}
	root, err := nofollow.Root()
	if err != nil {
		return err
	}
	for i, m := range mounts {
		if trees[i].fd < 0 {
			continue
		}
		if err := place(root, m.Dest, trees[i]); err != nil {
			return fmt.Errorf("%s: %w", m.Dest, err)
		}
	}
	// L12: every mount still where the list puts it, none hidden by a later one
	for i, m := range mounts {
		if trees[i].fd < 0 {
			continue
		}
		if err := verify(root, m.Dest, trees[i]); err != nil {
			return err
		}
	}
	// A read-only tmpfs only once the mount points of the mounts below it are made
	for i, m := range mounts {
		if m.Type == TypeTmpfs && !m.RW {
			if err := unix.MountSetattr(trees[i].fd, "", unix.AT_EMPTY_PATH, &unix.MountAttr{Attr_set: unix.MOUNT_ATTR_RDONLY}); err != nil {
				return fmt.Errorf("%s: Remounting read-only: %w", m.Dest, err)
			}
		}
	}
	// RemountLast (L12, L14): only this makes the root read-only, and the init of the FHS env runs nothing without it,
	// so a child released by a crash before here runs no app
	ro := unix.MountAttr{Attr_set: unix.MOUNT_ATTR_RDONLY}
	if err := unix.MountSetattr(root, "", unix.AT_EMPTY_PATH, &ro); err != nil {
		return fmt.Errorf("Remounting / read-only: %w", err)
	}
	return nil
}

// A cloned or new tree, not attached yet, fd -1 for a bind left out
type tree struct {
	fd  int
	dir bool
}

// clone makes m's tree in the helper's own mount namespace: a bind takes the mounts beneath its source, as bwrap's do,
// with the flags for every mount of the tree (L16)
func (l *List) clone(m Mount) (tree, error) {
	switch m.Type {
	case TypeTmpfs:
		return newFs(m.Type, unix.MOUNT_ATTR_NOSUID|unix.MOUNT_ATTR_NODEV, "mode", "0755")
	case TypeSysfs:
		attr := unix.MOUNT_ATTR_NOSUID | unix.MOUNT_ATTR_NODEV | unix.MOUNT_ATTR_NOEXEC
		if !m.RW {
			attr |= unix.MOUNT_ATTR_RDONLY
		}
		return newFs(m.Type, attr)
	}
	if err := l.Refusal(m.Source); err != nil {
		return tree{}, err
	}
	root, err := nofollow.Root()
	if err != nil {
		return tree{}, err
	}
	defer unix.Close(root)
	// NoLinkSource (L15)
	src, err := nofollow.Open(root, m.Source, nil)
	if m.Missing == MissingSkip && errors.Is(err, unix.ENOENT) {
		return tree{fd: -1}, nil
	}
	if err != nil {
		return tree{}, err
	}
	defer unix.Close(src)
	var st unix.Stat_t
	if err := unix.Fstat(src, &st); err != nil {
		return tree{}, err
	}
	fd, err := mounttree.Clone(src, !m.RW, true)
	if err != nil {
		return tree{}, fmt.Errorf("Cloning %s: %w", m.Source, err)
	}
	return tree{fd: fd, dir: st.Mode&unix.S_IFMT == unix.S_IFDIR}, nil
}

// newFs makes a filesystem of type fs with the options opts, name and value in turn, and mounts it detached
func newFs(fs string, attr int, opts ...string) (tree, error) {
	fc, err := unix.Fsopen(fs, unix.FSOPEN_CLOEXEC)
	if err != nil {
		return tree{}, fmt.Errorf("Opening a %s: %w", fs, err)
	}
	defer unix.Close(fc)
	for i := 0; i+1 < len(opts); i += 2 {
		if err := unix.FsconfigSetString(fc, opts[i], opts[i+1]); err != nil {
			return tree{}, err
		}
	}
	if err := unix.FsconfigCreate(fc); err != nil {
		return tree{}, fmt.Errorf("Creating a %s: %w", fs, err)
	}
	fd, err := unix.Fsmount(fc, unix.FSMOUNT_CLOEXEC, attr)
	if err != nil {
		return tree{}, fmt.Errorf("Mounting a %s: %w", fs, err)
	}
	return tree{fd: fd, dir: true}, nil
}

// place makes the mount point of dest, moves t onto it and checks the mount is at dest
func place(root int, dest string, t tree) error {
	point, err := walk(root, dest, true, t.dir)
	if err != nil {
		return err
	}
	defer unix.Close(point)
	if beforeMove != nil {
		beforeMove(dest)
	}
	if err := unix.MoveMount(t.fd, "", point, "", unix.MOVE_MOUNT_F_EMPTY_PATH|unix.MOVE_MOUNT_T_EMPTY_PATH); err != nil {
		return fmt.Errorf("Attaching: %w", err)
	}
	// VerifyAfterMount (L15): a sandbox sharing a read-write bind's source can rename the mount point between its walk
	// and the move, which follows the directory to its new name
	return verify(root, dest, t)
}

// verify checks that dest, walked again, is the root of t's mount
func verify(root int, dest string, t tree) error {
	at, err := walk(root, dest, false, t.dir)
	if err != nil {
		return err
	}
	defer unix.Close(at)
	want, err1 := mountID(t.fd)
	got, err2 := mountID(at)
	if err := errors.Join(err1, err2); err != nil {
		return err
	}
	if got != want {
		return fmt.Errorf("%s isn't the mount attached there: its mount point was moved, or a mount hides it", dest)
	}
	return nil
}

func mountID(fd int) (uint64, error) {
	var stx unix.Statx_t
	if err := unix.Statx(fd, "", unix.AT_EMPTY_PATH, unix.STATX_MNT_ID, &stx); err != nil {
		return 0, fmt.Errorf("Getting a mount id: %w", err)
	}
	if stx.Mask&unix.STATX_MNT_ID == 0 {
		return 0, errors.New("The kernel gives no mount id")
	}
	return stx.Mnt_id, nil
}
