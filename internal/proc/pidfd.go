// Package proc reads what the kernel tells about processes
package proc

import (
	"bufio"
	"fmt"
	"os"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

// PidOf returns the pid in our pid namespace
func PidOf(pidfd int) (int, error) {
	f, err := os.Open("/proc/self/fdinfo/" + strconv.Itoa(pidfd))
	if err != nil {
		return 0, fmt.Errorf("Reading pidfd info: %w", err)
	}
	defer f.Close()
	s := bufio.NewScanner(f)
	for s.Scan() {
		if v, ok := strings.CutPrefix(s.Text(), "Pid:"); ok {
			pid, err := strconv.Atoi(strings.TrimSpace(v))
			if err != nil || pid <= 0 {
				return 0, fmt.Errorf("Process has exited or is outside the broker's pid namespace")
			}
			return pid, nil
		}
	}
	return 0, fmt.Errorf("No pid in pidfd info")
}

// A pidfd turns readable when its process exits. A poll a signal interrupts (the Go runtime sends them to preempt
// goroutines) is no answer, so it's asked again
func Alive(pidfd int) bool {
	fds := []unix.PollFd{{Fd: int32(pidfd), Events: unix.POLLIN}}
	for {
		n, err := unix.Poll(fds, 0)
		if err != unix.EINTR {
			return n == 0
		}
	}
}
