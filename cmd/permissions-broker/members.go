package main

import (
	"errors"
	"fmt"
	"os"
	"strconv"

	"golang.org/x/sys/unix"
)

type nsKey struct{ dev, ino uint64 }

func keyOf(fd int) (nsKey, error) {
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return nsKey{}, err
	}
	return nsKey{st.Dev, st.Ino}, nil
}

// Takes fd. The walk ends at our own user namespace, whose parent we may not open
func (s *sandbox) below(fd int, seen map[nsKey]bool) bool {
	if s.userns == nil {
		unix.Close(fd)
		return false
	}
	top, err := keyOf(int(s.userns.Fd()))
	if err != nil {
		unix.Close(fd)
		return false
	}
	var walked []nsKey
	result := false
	for {
		k, err := keyOf(fd)
		if err != nil {
			break
		}
		if known, ok := seen[k]; ok {
			result = known
			break
		}
		walked = append(walked, k)
		if k == top {
			result = true
			break
		}
		up, err := unix.IoctlRetInt(fd, unix.NS_GET_PARENT)
		if err != nil {
			break
		}
		unix.Close(fd)
		fd = up
	}
	unix.Close(fd)
	for _, k := range walked {
		seen[k] = result
	}
	return result
}

// By namespace, not by ancestry: a re-entry (--shell, claude://) joins through nsenter from the host, so it descends
// from no process of the sandbox. As of now: the caller checks a pidfd after, where it matters
func (s *sandbox) contains(pid int) bool { return s.containsCached(pid, map[nsKey]bool{}) }

func (s *sandbox) containsCached(pid int, seen map[nsKey]bool) bool {
	user, err := unix.Open(fmt.Sprintf("/proc/%d/ns/user", pid), unix.O_RDONLY|unix.O_CLOEXEC, 0)
	if err != nil {
		return false
	}
	if s.below(user, seen) {
		return true
	}
	mnt, err := unix.Open(fmt.Sprintf("/proc/%d/ns/mnt", pid), unix.O_RDONLY|unix.O_CLOEXEC, 0)
	if err != nil {
		return false
	}
	owner, err := unix.IoctlRetInt(mnt, unix.NS_GET_USERNS)
	unix.Close(mnt)
	if err != nil {
		return false
	}
	return s.below(owner, seen)
}

func (s *sandbox) Members() []int {
	entries, _ := os.ReadDir("/proc")
	seen := map[nsKey]bool{}
	var pids []int
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil || pid == os.Getpid() {
			continue
		}
		if s.containsCached(pid, seen) {
			pids = append(pids, pid)
		}
	}
	return pids
}

// A copy of M1 is a mount namespace owned by a user namespace below that of the sandbox: a share now wouldn't reach
// it. Only the host can make one owned by that user namespace itself, as the clone helper does, so those don't count
func (s *sandbox) copied() (bool, error) {
	if s.mnt == nil || s.userns == nil {
		return false, errors.New("The sandbox's namespaces aren't known")
	}
	m1, err := keyOf(int(s.mnt.Fd()))
	if err != nil {
		return false, err
	}
	top, err := keyOf(int(s.userns.Fd()))
	if err != nil {
		return false, err
	}
	seen := map[nsKey]bool{}
	for _, pid := range s.Members() {
		mnt, err := unix.Open(fmt.Sprintf("/proc/%d/ns/mnt", pid), unix.O_RDONLY|unix.O_CLOEXEC, 0)
		if err != nil {
			continue
		}
		key, kerr := keyOf(mnt)
		owner, oerr := unix.IoctlRetInt(mnt, unix.NS_GET_USERNS)
		unix.Close(mnt)
		if kerr != nil || oerr != nil {
			continue
		}
		if k, err := keyOf(owner); err != nil || k == top || key == m1 {
			unix.Close(owner)
			continue
		}
		if s.below(owner, seen) {
			return true, nil
		}
	}
	return false, nil
}
