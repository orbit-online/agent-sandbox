package mounts

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"slices"
	"strings"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mountinfo"
	"golang.org/x/sys/unix"
)

// id is the device and inode of the directory on the host
type GrantDir struct{ path, id string }

func GrantDirOf(host, inSandbox string) (GrantDir, error) {
	var st unix.Stat_t
	if err := unix.Lstat(host, &st); err != nil {
		return GrantDir{}, fmt.Errorf("The grant directory: %w", err)
	}
	return GrantDir{path: inSandbox, id: fmt.Sprintf("%d:%d", st.Dev, st.Ino)}, nil
}

// Tests replace it, to run the test binary as the helper
var Executable = os.Executable

// From PATH: the package's wrapper puts util-linux first
var nsenter = "nsenter"

type Sandbox interface {
	Check() error
	// user owns mnt
	Namespaces() (user, mnt, uts *os.File)
	Mountinfo() ([]mountinfo.Line, error)
	Members() []int
}

// The files of extra go to fd 6 on. With --user alone, nsenter (util-linux 2.42.3) enters the user namespace in its
// first pass, which then leaves --keep-caps without effect: hence the sandbox's uts namespace too, which the helpers
// have no use for
func inM1(s Sandbox, dir GrantDir, extra []*os.File, helper string, args ...string) error {
	if err := s.Check(); err != nil {
		return err
	}
	self, err := Executable()
	if err != nil {
		return fmt.Errorf("Find own executable: %w", err)
	}
	cmd := exec.Command(nsenter, append([]string{"--user=/proc/self/fd/3", "--uts=/proc/self/fd/5",
		"--preserve-credentials", "--keep-caps", "--", self, helper, dir.path, dir.id}, args...)...)
	user, mnt, uts := s.Namespaces()
	cmd.ExtraFiles = append([]*os.File{user, mnt, uts}, extra...)
	if out, err := cmd.CombinedOutput(); err != nil {
		return errors.New(strings.TrimSpace(string(out)))
	}
	return nil
}

func Share(s Sandbox, dir GrantDir) error {
	if err := inM1(s, dir, nil, "make-shared"); err != nil {
		return fmt.Errorf("Make %s shared: %w", dir.path, err)
	}
	return nil
}

func Detach(s Sandbox, dir GrantDir, names ...string) error {
	if len(names) == 0 {
		return nil
	}
	if err := inM1(s, dir, nil, "detach", names...); err != nil {
		return fmt.Errorf("Unmount %s: %w", strings.Join(names, ", "), err)
	}
	return nil
}

// The mount table is read from the host: in M1, /proc is that of the sandbox, where the helper isn't
func DetachBelow(s Sandbox, dir GrantDir) error {
	lines, err := s.Mountinfo()
	if err != nil {
		return err
	}
	var names []string
	for _, p := range mountinfo.Below(lines, dir.path) {
		name, _, _ := strings.Cut(strings.TrimPrefix(p, dir.path+"/"), "/")
		if !slices.Contains(names, name) {
			names = append(names, name)
		}
	}
	return Detach(s, dir, names...)
}

// On this thread alone: the threads of Go share their filesystem context, which setns refuses. In M1 the sandbox can
// put a directory of its own in place of a mountpoint, so the grant directory is reached without links and must be a
// mount root with the device and inode of the directory on the host
func enterM1(path, id string) (int, error) {
	// The process ends with the helper, on this thread
	runtime.LockOSThread()
	if err := unix.Unshare(unix.CLONE_FS); err != nil {
		return -1, fmt.Errorf("Unshare the filesystem context: %w", err)
	}
	if err := unix.Setns(4, unix.CLONE_NEWNS); err != nil {
		return -1, fmt.Errorf("Join the sandbox's mount namespace: %w (%s)", err, credentials())
	}
	fd, err := unix.Openat2(unix.AT_FDCWD, path, &unix.OpenHow{Flags: unix.O_PATH | unix.O_DIRECTORY | unix.O_CLOEXEC,
		Resolve: unix.RESOLVE_NO_SYMLINKS})
	if err != nil {
		return -1, fmt.Errorf("Open %s in the sandbox without links: %w", path, err)
	}
	var st unix.Stat_t
	var stx unix.Statx_t
	if unix.Fstat(fd, &st) != nil || unix.Statx(fd, "", unix.AT_EMPTY_PATH, 0, &stx) != nil ||
		fmt.Sprintf("%d:%d", st.Dev, st.Ino) != id || stx.Attributes&unix.STATX_ATTR_MOUNT_ROOT == 0 {
		unix.Close(fd)
		return -1, fmt.Errorf("%s in the sandbox isn't the grant directory: it was replaced", path)
	}
	return fd, nil
}

func checkName(name string) error {
	if name == "" || name == "." || name == ".." || strings.Contains(name, "/") {
		return fmt.Errorf("%q isn't an entry of the grant directory", name)
	}
	return nil
}

func MakeShared(path, id string) error {
	dir, err := enterM1(path, id)
	if err != nil {
		return err
	}
	return unix.MountSetattr(dir, "", unix.AT_EMPTY_PATH, &unix.MountAttr{Propagation: unix.MS_SHARED})
}

func MoveTree(path, id, name string) error {
	if err := checkName(name); err != nil {
		return err
	}
	dir, err := enterM1(path, id)
	if err != nil {
		return err
	}
	if err := unix.MoveMount(6, "", dir, name, unix.MOVE_MOUNT_F_EMPTY_PATH); err != nil {
		return fmt.Errorf("Attach at %s/%s: %w", path, name, err)
	}
	return nil
}

func DetachHelper(path, id string, names []string) error {
	for _, n := range names {
		if err := checkName(n); err != nil {
			return err
		}
	}
	dir, err := enterM1(path, id)
	if err != nil {
		return err
	}
	if err := unix.Fchdir(dir); err != nil {
		return err
	}
	for _, n := range names {
		if err := unix.Unmount(n, unix.MNT_DETACH|unix.UMOUNT_NOFOLLOW); err != nil && !errors.Is(err, unix.EINVAL) {
			return fmt.Errorf("Unmount %s/%s: %w", path, n, err)
		}
	}
	return nil
}
