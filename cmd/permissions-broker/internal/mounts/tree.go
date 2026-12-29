package mounts

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/orbit-online/agent-sandbox/internal/mounttree"
	"github.com/orbit-online/agent-sandbox/internal/nofollow"

	"golang.org/x/sys/unix"
)

// Attach returns the tree, now the mount in M1, and the source as the clone opened it
func Attach(s Sandbox, root, rel string, ro bool, dir GrantDir, name string) (*os.File, string, error) {
	if err := s.Check(); err != nil {
		return nil, "", err
	}
	self, err := Executable()
	if err != nil {
		return nil, "", fmt.Errorf("Finding own executable: %w", err)
	}
	pair, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_SEQPACKET|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return nil, "", err
	}
	ours, theirs := os.NewFile(uintptr(pair[0]), "clone"), os.NewFile(uintptr(pair[1]), "clone-helper")
	defer ours.Close()
	mode := "rw"
	if ro {
		mode = "ro"
	}
	user, _, uts := s.Namespaces()
	clone := mounttree.Command(self, user, theirs, uts, nil, "clone-tree", root, rel, mode)
	out, err := clone.CombinedOutput()
	theirs.Close()
	if err != nil {
		return nil, "", fmt.Errorf("Cloning %s: %s", filepath.Join(root, rel), strings.TrimSpace(string(out)))
	}
	tree, resolvedPath, err := recvTree(int(ours.Fd()))
	if err != nil {
		return nil, "", err
	}
	if err := inM1(s, dir, []*os.File{tree}, "move-tree", name); err != nil {
		tree.Close()
		return nil, "", fmt.Errorf("Mounting %s/%s: %w", dir.path, name, err)
	}
	return tree, resolvedPath, nil
}

func recvTree(sock int) (*os.File, string, error) {
	buf := make([]byte, 4096)
	oob := make([]byte, unix.CmsgSpace(4))
	// Close-on-exec from the start: a command the daemon starts meanwhile mustn't inherit the tree
	n, oobn, _, _, err := unix.Recvmsg(sock, buf, oob, unix.MSG_CMSG_CLOEXEC)
	if err != nil {
		return nil, "", fmt.Errorf("Receiving the cloned tree: %w", err)
	}
	msgs, err := unix.ParseSocketControlMessage(oob[:oobn])
	if err != nil || len(msgs) != 1 {
		return nil, "", errors.New("The clone helper sent no tree")
	}
	fds, err := unix.ParseUnixRights(&msgs[0])
	if err != nil || len(fds) != 1 {
		return nil, "", errors.New("The clone helper sent no tree")
	}
	return os.NewFile(uintptr(fds[0]), "tree"), string(buf[:n]), nil
}

// In a mount namespace of its own: open_tree clones only from the mount namespace of the caller
func CloneTree(root, rel, mode string) error {
	// The new mount namespace is this thread's, so everything below stays on it; the process ends after
	runtime.LockOSThread()
	if err := unix.Unshare(unix.CLONE_FS | unix.CLONE_NEWNS); err != nil {
		return fmt.Errorf("Unsharing a mount namespace: %w (%s)", err, mounttree.Credentials())
	}
	slash, err := nofollow.Root()
	if err != nil {
		return err
	}
	defer unix.Close(slash)
	// The sandbox can plant a link under a ceiling root that leads to what only the daemon can read (S11)
	fd, err := nofollow.Open(slash, filepath.Join(root, rel), nil)
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	tree, err := mounttree.Clone(fd, mode == "ro", true)
	if err != nil {
		return fmt.Errorf("Cloning %s: %w", rel, err)
	}
	defer unix.Close(tree)
	opened, err := os.Readlink(fmt.Sprintf("/proc/self/fd/%d", fd))
	if err != nil {
		return err
	}
	if err := unix.Sendmsg(4, []byte(opened), unix.UnixRights(tree), nil, 0); err != nil {
		return fmt.Errorf("Sending the tree: %w", err)
	}
	return nil
}
