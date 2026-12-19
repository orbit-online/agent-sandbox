package mounttree

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"syscall"
	"testing"

	"golang.org/x/sys/unix"
)

// The tests run in a user and mount namespace of their own, to mount a tmpfs without nosuid and nodev
func TestMain(m *testing.M) {
	if os.Getenv("MOUNTTREE_TEST") == "" {
		cmd := exec.Command("/proc/self/exe", os.Args[1:]...)
		cmd.Env = append(os.Environ(), "MOUNTTREE_TEST=1")
		cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
		cmd.SysProcAttr = &syscall.SysProcAttr{
			Cloneflags:  syscall.CLONE_NEWUSER | syscall.CLONE_NEWNS,
			UidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: os.Getuid(), Size: 1}},
			GidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: os.Getgid(), Size: 1}},
		}
		if err := cmd.Run(); err != nil {
			var exit *exec.ExitError
			if errors.As(err, &exit) {
				os.Exit(exit.ExitCode())
			}
			fmt.Fprintln(os.Stderr, "Start the tests in a user namespace of their own:", err)
			os.Exit(1)
		}
		os.Exit(0)
	}
	os.Exit(m.Run())
}

// L16, S11: every clone is nosuid, nodev unless it is a device node, and read-only if asked, whatever its source's
// mount has
func TestCloneFlags(t *testing.T) {
	d := t.TempDir()
	if err := unix.Mount("tmpfs", d, "tmpfs", 0, ""); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { unix.Unmount(d, unix.MNT_DETACH) })
	if err := os.WriteFile(d+"/f", nil, 0o644); err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		path string
		ro   bool
		want int64
	}{
		{d, false, unix.ST_NOSUID | unix.ST_NODEV},
		{d + "/f", true, unix.ST_NOSUID | unix.ST_NODEV | unix.ST_RDONLY},
		{"/dev/null", false, unix.ST_NOSUID},
	} {
		fd, err := unix.Open(c.path, unix.O_PATH|unix.O_CLOEXEC, 0)
		if err != nil {
			t.Fatal(err)
		}
		tree, err := Clone(fd, c.ro, false)
		unix.Close(fd)
		if err != nil {
			t.Fatal(err)
		}
		var st unix.Statfs_t
		err = unix.Fstatfs(tree, &st)
		unix.Close(tree)
		if mask := int64(unix.ST_NOSUID | unix.ST_NODEV | unix.ST_RDONLY); err != nil || st.Flags&mask != c.want {
			t.Errorf("%s, ro %t: flags %#x, %v, want %#x", c.path, c.ro, st.Flags&mask, err, c.want)
		}
	}
}
