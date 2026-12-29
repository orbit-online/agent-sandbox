package main

import (
	"errors"
	"fmt"
	"os"
	"time"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mountinfo"
	"github.com/orbit-online/agent-sandbox/internal/proc"
	sbx "github.com/orbit-online/agent-sandbox/internal/sandbox"
)

type sandbox struct {
	pid              int
	pidfd            int
	userns, mnt, uts *os.File
}

func findSandbox(appID string) (*sandbox, error) {
	runtime := os.Getenv("XDG_RUNTIME_DIR")
	for range 300 {
		if sb, err := lookupSandbox(runtime, appID); err == nil {
			return sb, nil
		}
		time.Sleep(200 * time.Millisecond)
	}
	return nil, fmt.Errorf("No running sandbox for %s", appID)
}

func lookupSandbox(runtime, appID string) (*sandbox, error) {
	pid, fd, err := sbx.Find(runtime, appID)
	if err != nil {
		return nil, err
	}
	sb, err := pinSandbox(pid, fd)
	if err != nil {
		unix.Close(fd)
		return nil, err
	}
	return sb, nil
}

// pidfd tells that pid named the process throughout
func pinSandbox(pid, pidfd int) (*sandbox, error) {
	s := &sandbox{pid: pid, pidfd: pidfd}
	var err error
	if s.mnt, err = os.Open(fmt.Sprintf("/proc/%d/ns/mnt", pid)); err != nil {
		return nil, fmt.Errorf("Opening the sandbox's mount namespace: %w", err)
	}
	if s.uts, err = os.Open(fmt.Sprintf("/proc/%d/ns/uts", pid)); err != nil {
		s.close()
		return nil, fmt.Errorf("Opening the sandbox's uts namespace: %w", err)
	}
	ownerFd, err := unix.IoctlRetInt(int(s.mnt.Fd()), unix.NS_GET_USERNS)
	if err != nil {
		s.close()
		return nil, fmt.Errorf("Finding the owner of the sandbox's mount namespace: %w", err)
	}
	s.userns = os.NewFile(uintptr(ownerFd), "userns")
	parentFd, err := unix.IoctlRetInt(ownerFd, unix.NS_GET_PARENT)
	if err != nil {
		s.close()
		return nil, fmt.Errorf("Finding the parent of the sandbox's user namespace: %w", err)
	}
	parentNs := os.NewFile(uintptr(parentFd), "userns")
	defer parentNs.Close()
	switch {
	case !sameFile(parentNs, "/proc/self/ns/user"):
		err = errors.New("The sandbox's user namespace isn't a child of ours")
	case !sameFile(s.userns, fmt.Sprintf("/proc/%d/ns/user", pid)):
		err = errors.New("The sandbox's process isn't in the user namespace owning its mount namespace")
	case !proc.Alive(pidfd):
		err = errors.New("The sandbox ended")
	}
	if err != nil {
		s.close()
		return nil, err
	}
	return s, nil
}

func (s *sandbox) close() {
	for _, f := range []*os.File{s.userns, s.mnt, s.uts} {
		if f != nil {
			f.Close()
		}
	}
}

func sameFile(f *os.File, path string) bool {
	var a, b unix.Stat_t
	if unix.Fstat(int(f.Fd()), &a) != nil || unix.Stat(path, &b) != nil {
		return false
	}
	return a.Dev == b.Dev && a.Ino == b.Ino
}

func (s *sandbox) Check() error {
	if s.mnt == nil {
		return errors.New("The sandbox's namespaces aren't known")
	}
	if !sameFile(s.mnt, fmt.Sprintf("/proc/%d/ns/mnt", s.pid)) || !sameFile(s.userns, fmt.Sprintf("/proc/%d/ns/user", s.pid)) {
		if !s.alive() {
			return errors.New("The sandbox ended")
		}
		return errors.New("The sandbox's process left the namespaces it started in")
	}
	if !s.alive() {
		return errors.New("The sandbox ended")
	}
	return nil
}

// /proc/<pid>/mountinfo shows the mount namespace the task had at the open, so pid is checked before and after
func (s *sandbox) Mountinfo() ([]mountinfo.Line, error) {
	if err := s.Check(); err != nil {
		return nil, err
	}
	f, err := os.Open(fmt.Sprintf("/proc/%d/mountinfo", s.pid))
	if err != nil {
		return nil, err
	}
	defer f.Close()
	if err := s.Check(); err != nil {
		return nil, err
	}
	return mountinfo.Parse(f)
}

func (s *sandbox) Namespaces() (user, mnt, uts *os.File) { return s.userns, s.mnt, s.uts }

func (s *sandbox) alive() bool { return proc.Alive(s.pidfd) }
