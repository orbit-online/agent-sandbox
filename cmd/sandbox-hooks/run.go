package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"os/exec"
	"runtime"
	"strconv"
	"syscall"
	"time"

	"github.com/orbit-online/agent-sandbox/internal/hookout"
	"golang.org/x/sys/unix"
)

var hookTimeout = 30 * time.Second

// main exits 3 for it, so the launcher starts the sandbox anyway and says so
var errHooks = errors.New("A hook failed")

// Each child copies the credentials of this locked thread: the group of the wrapper as real, effective and saved gid
// (bash without -p drops an effective gid other than the real one), and per hook its capabilities alone as inheritable
// and ambient, so that is all it holds after the exec
func runHooks(list []hook, phase string, uid int, name string, files []*os.File) error {
	runtime.LockOSThread()
	// Never unlocked: the thread's credentials stay changed, so it goes when the goroutine ends
	if egid := unix.Getegid(); unix.Setresgid(egid, egid, egid) != nil {
		return fmt.Errorf("Taking gid %d for the hooks", egid)
	}
	failed := false
	for _, h := range list {
		out := hookout.NewTail(os.Stderr)
		if err := runHook(h, phase, uid, name, files, out); err != nil {
			slog.Error("Hook failed", "phase", phase, "hook", h.Path, "err", err)
			if failed {
				os.Stdout.WriteString("\n")
			}
			os.Stdout.WriteString(hookout.Report(h.Path, err, out) + "\n")
			failed = true
		}
	}
	if failed {
		return errHooks
	}
	return nil
}

// Past it, a process the hook left running writes to a closed pipe (EPIPE), and nothing reaches the journal
var hookOutputDelay = time.Second

func runHook(h hook, phase string, uid int, name string, files []*os.File, out *hookout.Tail) error {
	if err := capsFor(h.caps); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), hookTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, h.Path, phase, strconv.Itoa(uid), name)
	// Not nil, which would pass on the caller's environment
	cmd.Env = []string{}
	cmd.Dir = "/"
	cmd.Stdout, cmd.Stderr = out, out
	cmd.WaitDelay = hookOutputDelay
	cmd.ExtraFiles = files
	cmd.SysProcAttr = &syscall.SysProcAttr{AmbientCaps: h.caps, Pdeathsig: syscall.SIGKILL, Setpgid: true}
	// Cancel the whole process group so the hook's children receive the signal too.
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	err := cmd.Run()
	if ctx.Err() != nil {
		return fmt.Errorf("Killed after %s", hookTimeout)
	}
	if errors.Is(err, exec.ErrWaitDelay) {
		// It succeeded, and left something running that holds its output
		slog.Warn("Hook left a process holding its output, which no longer reaches the journal", "hook", h.Path)
		return nil
	}
	return err
}

// The child raises the inheritable set as ambient. The wrapper holds the union of what the hooks declare, so a
// capability it doesn't hold is an error
func capsFor(caps []uintptr) error {
	if err := unix.Prctl(unix.PR_CAP_AMBIENT, unix.PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0); err != nil {
		return fmt.Errorf("Clearing the ambient capabilities: %w", err)
	}
	hdr := unix.CapUserHeader{Version: unix.LINUX_CAPABILITY_VERSION_3}
	var data [2]unix.CapUserData
	if err := unix.Capget(&hdr, &data[0]); err != nil {
		return fmt.Errorf("Reading the capabilities: %w", err)
	}
	data[0].Inheritable, data[1].Inheritable = 0, 0
	for _, c := range caps {
		if data[c/32].Permitted&(1<<(c%32)) == 0 {
			return fmt.Errorf("The wrapper doesn't hold capability %d", c)
		}
		data[c/32].Inheritable |= 1 << (c % 32)
	}
	if err := unix.Capset(&hdr, &data[0]); err != nil {
		return fmt.Errorf("Setting the inheritable capabilities: %w", err)
	}
	return nil
}
