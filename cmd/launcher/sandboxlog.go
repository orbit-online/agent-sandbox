package main

import (
	"errors"
	"fmt"
	"net"
	"os"
	"sync"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/proc"
	"github.com/orbit-online/agent-sandbox/internal/sandbox"
)

// sandboxLog writes to the stdout socket of the journald in the sandbox. It connects at the first line that finds the
// socket, so lines before the systemd --user of the sandbox listens there are dropped; a line on a broken connection
// too, and the next one connects again
type sandboxLog struct {
	mu   sync.Mutex
	dial func() (net.Conn, error)
	conn net.Conn
}

func (s *sandboxLog) Write(b []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.conn == nil {
		c, err := s.dial()
		if err != nil {
			return len(b), nil
		}
		s.conn = c
	}
	if _, err := s.conn.Write(b); err != nil {
		s.conn.Close()
		s.conn = nil
	}
	return len(b), nil
}

func (s *sandboxLog) close() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.conn != nil {
		s.conn.Close()
	}
}

// The root of the child of the outer bwrap: the /run of the FHS env is a bind of its /run
func dialSandboxLog(appID, ident string) (net.Conn, error) {
	pid, pidfd, err := sandbox.Find(os.Getenv("XDG_RUNTIME_DIR"), appID)
	if err != nil {
		return nil, err
	}
	defer unix.Close(pidfd)
	root, err := unix.Open(fmt.Sprintf("/proc/%d/root", pid), unix.O_PATH|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	defer unix.Close(root)
	if !proc.Alive(pidfd) {
		return nil, errors.New("The sandbox exited")
	}
	return dialStdout(root, ident)
}

func dialStdout(root int, ident string) (net.Conn, error) {
	fd, err := openStdout(root)
	if err != nil {
		return nil, err
	}
	defer unix.Close(fd)
	c, err := net.Dial("unix", fmt.Sprintf("/proc/self/fd/%d", fd))
	if err != nil {
		return nil, err
	}
	// The header sd_journal_stream_fd sends: identifier, no unit, priority info, level prefixes, no forwarding
	if _, err := fmt.Fprintf(c, "%s\n\n6\n1\n0\n0\n0\n", ident); err != nil {
		c.Close()
		return nil, err
	}
	return c, nil
}

// The socket is reached from the host, so a link in the sandbox would resolve there: one to the stdout socket of the
// host side would put the output of the app among the lines of the launcher (models/journal.als, SocketOwn). No link,
// and no mount below /run: the sockets of the host come in as mounts of their own and a hard link can't cross into
// the tmpfs, so a socket on it was bound by a process of the sandbox
func openStdout(root int) (int, error) {
	run, err := unix.Openat2(root, "run", &unix.OpenHow{Flags: unix.O_PATH | unix.O_DIRECTORY | unix.O_CLOEXEC,
		Resolve: unix.RESOLVE_BENEATH | unix.RESOLVE_NO_SYMLINKS})
	if err != nil {
		return -1, fmt.Errorf("Open /run of the sandbox: %w", err)
	}
	defer unix.Close(run)
	fd, err := unix.Openat2(run, "systemd/journal/stdout", &unix.OpenHow{Flags: unix.O_PATH | unix.O_CLOEXEC,
		Resolve: unix.RESOLVE_BENEATH | unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_NO_XDEV})
	if err != nil {
		return -1, fmt.Errorf("Open the journal socket of the sandbox: %w", err)
	}
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		unix.Close(fd)
		return -1, err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFSOCK {
		unix.Close(fd)
		return -1, errors.New("The journal socket of the sandbox isn't a socket")
	}
	return fd, nil
}
