// Package mounttree is what the host's helpers share to mount into a sandbox: running one with every capability in the
// user namespace that owns the sandbox's mount namespace, on the host's mounts, and cloning a tree there
package mounttree

import (
	"fmt"
	"os"
	"os/exec"
	"strings"

	"golang.org/x/sys/unix"
)

// From PATH: each package's wrapper puts util-linux first
const nsenter = "nsenter"

// Command runs exe with args in the user namespace user, with fd4 at fd 4 and extra from fd 6 on. With --user alone,
// nsenter (util-linux 2.42.3) enters the user namespace in its first pass, which then leaves --keep-caps without
// effect: hence the sandbox's uts namespace too, which the helpers have no use for
func Command(exe string, user, fd4, uts *os.File, extra []*os.File, args ...string) *exec.Cmd {
	cmd := exec.Command(nsenter, append([]string{"--user=/proc/self/fd/3", "--uts=/proc/self/fd/5",
		"--preserve-credentials", "--keep-caps", "--", exe}, args...)...)
	cmd.ExtraFiles = append([]*os.File{user, fd4, uts}, extra...)
	return cmd
}

// Clone clones the mount at fd, with the mounts beneath it if recursive, and sets on every mount it cloned nosuid,
// nodev unless fd is a device node, and ro if asked
func Clone(fd int, ro, recursive bool) (int, error) {
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return -1, err
	}
	attr := uint64(unix.MOUNT_ATTR_NOSUID)
	if t := st.Mode & unix.S_IFMT; t != unix.S_IFCHR && t != unix.S_IFBLK {
		attr |= unix.MOUNT_ATTR_NODEV
	}
	if ro {
		attr |= unix.MOUNT_ATTR_RDONLY
	}
	flags := uint(unix.OPEN_TREE_CLONE | unix.OPEN_TREE_CLOEXEC | unix.AT_EMPTY_PATH)
	setFlags := unix.AT_EMPTY_PATH
	if recursive {
		flags |= unix.AT_RECURSIVE
		setFlags |= unix.AT_RECURSIVE
	}
	tree, err := unix.OpenTree(fd, "", flags)
	if err != nil {
		return -1, err
	}
	if err := unix.MountSetattr(tree, "", uint(setFlags), &unix.MountAttr{Attr_set: attr}); err != nil {
		unix.Close(tree)
		return -1, fmt.Errorf("Setting the attributes: %w", err)
	}
	return tree, nil
}

// Credentials describes this process's ids and capabilities, for errors where they're the likely cause
func Credentials() string {
	status, _ := os.ReadFile("/proc/self/status")
	var parts []string
	for _, line := range strings.Split(string(status), "\n") {
		for _, k := range []string{"Uid:", "CapPrm:", "CapEff:", "CapAmb:", "NoNewPrivs:"} {
			if strings.HasPrefix(line, k) {
				parts = append(parts, strings.Join(strings.Fields(line), " "))
			}
		}
	}
	bits, _ := unix.PrctlRetInt(unix.PR_GET_SECUREBITS, 0, 0, 0, 0)
	user, _ := os.Readlink("/proc/self/ns/user")
	return strings.Join(append(parts, fmt.Sprintf("securebits %#x", bits), user), ", ")
}
