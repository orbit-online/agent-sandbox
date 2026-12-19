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

	"github.com/orbit-online/agent-sandbox/internal/mounttree"
	"github.com/orbit-online/agent-sandbox/internal/nofollow"
)

// Mount is one mount of the list: a bind of Source (kind ro or rw) or a tmpfs, at Dest in M2. An Optional bind is
// skipped when its source doesn't exist
type Mount struct {
	Kind     string `json:"kind"`
	Source   string `json:"source,omitempty"`
	Dest     string `json:"dest"`
	Optional bool   `json:"optional,omitempty"`
}

// UIDToken in a destination stands for the uid Load runs as, the user's, which the sandbox keeps as its own
const UIDToken = "{uid}"

// List is a launcher's mounts, with what the module's sourceRefusal checks their sources against: every launcher's
// state dir, the parts of its own the sandbox has anyway, and the name of the launchers' runtime dir
type List struct {
	Mounts     []Mount  `json:"mounts"`
	StateDirs  []string `json:"stateDirs"`
	Own        []string `json:"own"`
	RuntimeDir string   `json:"runtimeDir"`
}

// Load reads a list and refuses one the helper couldn't attach as written
func Load(path string) (*List, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("Read the mount list: %w", err)
	}
	l, err := decode(bytes.NewReader(data))
	if err == nil {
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
		if !slices.Contains([]string{"ro", "rw", "tmpfs"}, m.Kind) || (m.Kind == "tmpfs") != (m.Source == "") ||
			m.Kind == "tmpfs" && m.Optional {
			return fmt.Errorf("%s: kind %q with source %q", m.Dest, m.Kind, m.Source)
		}
		if m.Source != "" && !clean(m.Source) {
			return fmt.Errorf("%s: source %q isn't a clean absolute path", m.Dest, m.Source)
		}
	}
	for _, p := range slices.Concat(l.StateDirs, l.Own) {
		if !clean(p) {
			return fmt.Errorf("%q isn't a clean absolute path", p)
		}
	}
	if l.RuntimeDir == "" || strings.Contains(l.RuntimeDir, "/") {
		return fmt.Errorf("runtimeDir %q isn't a name", l.RuntimeDir)
	}
	return nil
}

// The binary that runs Helper when called with the argument attach. Overridden by the tests
var Executable = os.Executable

// Into attaches the list into the mount namespace mnt and remounts its root read-only after the last mount, as a helper
// in the user namespace user, the parent of the one owning mnt, with the uts namespace uts, which user owns. In the
// owner itself nsenter would have to join uts without a capability there (mounttree.Command)
func (l *List) Into(user, mnt, uts *os.File) error {
	self, err := Executable()
	if err != nil {
		return fmt.Errorf("Find own executable: %w", err)
	}
	data, err := json.Marshal(l)
	if err != nil {
		return err
	}
	cmd := mounttree.Command(self, user, mnt, uts, nil, "attach")
	cmd.Stdin = bytes.NewReader(data)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("Attach the launcher's mounts: %s (%w)", strings.TrimSpace(string(out)), err)
	}
	return nil
}

// A test's step between making a mount point and moving the tree onto it, in M2
var beforeMove func(dest string)

// Helper is the attach helper, run with every capability in the parent of the user namespace owning M2 (fd 4), the
// list on stdin
func Helper(in io.Reader) error {
	l, err := parse(in)
	if err != nil {
		return err
	}
	// The process ends with the helper, on this thread, which alone joins M2
	runtime.LockOSThread()
	// A mount namespace of its own, copied from the host's, to clone the sources in: open_tree clones only from the
	// caller's own
	if err := unix.Unshare(unix.CLONE_FS | unix.CLONE_NEWNS); err != nil {
		return fmt.Errorf("Unshare a mount namespace: %w (%s)", err, mounttree.Credentials())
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
		return fmt.Errorf("Join the app's mount namespace: %w (%s)", err, mounttree.Credentials())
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
	// RemountLast (L12, L14): only this makes the root read-only, and the init of the FHS env runs nothing without it,
	// so a child released by a crash before here runs no app
	ro := unix.MountAttr{Attr_set: unix.MOUNT_ATTR_RDONLY}
	if err := unix.MountSetattr(root, "", unix.AT_EMPTY_PATH, &ro); err != nil {
		return fmt.Errorf("Remount / read-only: %w", err)
	}
	return nil
}

// A cloned or new tree, not attached yet, fd -1 for an optional bind whose source is missing
type tree struct {
	fd  int
	dir bool
}

// clone makes m's tree in the helper's own mount namespace: a bind takes the mounts beneath its source, as bwrap's do,
// with the flags for every mount of the tree (L16)
func (l *List) clone(m Mount) (tree, error) {
	if m.Kind == "tmpfs" {
		fs, err := unix.Fsopen("tmpfs", unix.FSOPEN_CLOEXEC)
		if err != nil {
			return tree{}, fmt.Errorf("Open a tmpfs: %w", err)
		}
		defer unix.Close(fs)
		if err := unix.FsconfigSetString(fs, "mode", "0755"); err != nil {
			return tree{}, err
		}
		if err := unix.FsconfigCreate(fs); err != nil {
			return tree{}, fmt.Errorf("Create a tmpfs: %w", err)
		}
		fd, err := unix.Fsmount(fs, unix.FSMOUNT_CLOEXEC, unix.MOUNT_ATTR_NOSUID|unix.MOUNT_ATTR_NODEV)
		if err != nil {
			return tree{}, fmt.Errorf("Mount a tmpfs: %w", err)
		}
		return tree{fd: fd, dir: true}, nil
	}
	if err := l.refused(m.Source); err != nil {
		return tree{}, err
	}
	root, err := nofollow.Root()
	if err != nil {
		return tree{}, err
	}
	defer unix.Close(root)
	// NoLinkSource (L15)
	src, err := nofollow.Open(root, m.Source, nil)
	if m.Optional && errors.Is(err, unix.ENOENT) {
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
	fd, err := mounttree.Clone(src, m.Kind == "ro", true)
	if err != nil {
		return tree{}, fmt.Errorf("Clone %s: %w", m.Source, err)
	}
	return tree{fd: fd, dir: st.Mode&unix.S_IFMT == unix.S_IFDIR}, nil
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
		return fmt.Errorf("Attach: %w", err)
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
		return 0, fmt.Errorf("Get a mount id: %w", err)
	}
	if stx.Mask&unix.STATX_MNT_ID == 0 {
		return 0, errors.New("The kernel gives no mount id")
	}
	return stx.Mnt_id, nil
}
