package main

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// heldChild starts a stand-in for bwrap's child: bash blocked reading fd 24, the read end of a pipe whose write end it
// returns, as bwrap reads its block fd. Once the read returns it records its status in dir/released: 0 on the byte,
// 1 on EOF
func heldChild(t *testing.T, dir, script string) (*exec.Cmd, *os.File, int) {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("bash", "-c", script)
	cmd.ExtraFiles = make([]*os.File, bwrapHoldFd-2)
	cmd.ExtraFiles[bwrapHoldFd-3] = r
	cmd.Dir = dir
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	r.Close()
	pidfd, err := unix.PidfdOpen(cmd.Process.Pid, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { w.Close(); cmd.Process.Kill(); cmd.Wait(); unix.Close(pidfd) })
	return cmd, w, pidfd
}

const blocked = `read -r -u 24 l; echo "released $?" >released`

// waitHeld returns once the child holds no CAP_SYS_ADMIN, as bwrap's after its setup, not while it holds it, and not
// for a child that exited
func TestWaitHeld(t *testing.T) {
	dir := t.TempDir()
	held, _, _ := heldChild(t, dir, blocked)
	if err := waitHeld(held.Process.Pid, 5*time.Second); err != nil {
		t.Errorf("Without CAP_SYS_ADMIN: %v", err)
	}
	// Every capability in a user namespace of its own, as bwrap's child while it sets up
	setup := exec.Command("sleep", "10")
	setup.SysProcAttr = &syscall.SysProcAttr{
		Cloneflags:  syscall.CLONE_NEWUSER,
		UidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: os.Getuid(), Size: 1}},
		GidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: os.Getgid(), Size: 1}},
	}
	if err := setup.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { setup.Process.Kill(); setup.Wait() }()
	if err := waitHeld(setup.Process.Pid, 200*time.Millisecond); err == nil {
		t.Error("Took a child with CAP_SYS_ADMIN for held")
	}
	gone := exec.Command("true")
	if err := gone.Run(); err != nil {
		t.Fatal(err)
	}
	if err := waitHeld(gone.Process.Pid, 5*time.Second); err == nil || !strings.Contains(err.Error(), "exited") {
		t.Errorf("A child that exited: %v", err)
	}
}

// tool writes a stand-in for sandbox-hold that runs script
func tool(t *testing.T, dir, script string) string {
	t.Helper()
	p := filepath.Join(dir, "sandbox-hold")
	if err := os.WriteFile(p, []byte("#!/bin/sh\n"+script+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return p
}

// L12: once sandbox-hold answers, the child gets the byte and goes on
func TestHoldReleases(t *testing.T) {
	dir := t.TempDir()
	child, w, pidfd := heldChild(t, dir, blocked)
	if err := holdChild(tool(t, dir, `echo "$@" >`+dir+`/asked`), child.Process.Pid, pidfd, w, 5*time.Second, 5*time.Second); err != nil {
		t.Fatal(err)
	}
	if err := child.Wait(); err != nil {
		t.Fatal(err)
	}
	for name, want := range map[string]string{"released": "released 0", "asked": strconv.Itoa(child.Process.Pid)} {
		if got, _ := os.ReadFile(filepath.Join(dir, name)); strings.TrimSpace(string(got)) != want {
			t.Errorf("%s: %q, want %q", name, got, want)
		}
	}
}

// L12, KillBeforeRelease: a refusal and an answer past its time kill the child
// before holdChild returns, while the hold's write end is still open; closed after, it finds the child dead, not
// waiting to read EOF as a go
func TestHoldKillsBeforeRelease(t *testing.T) {
	for _, tc := range []struct {
		name, child, tool string
		setup             time.Duration
	}{
		{"refused", blocked, "exit 1", 5 * time.Second},
		{"no answer", blocked, "exec sleep 10", 5 * time.Second},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			child, w, pidfd := heldChild(t, dir, tc.child)
			if err := holdChild(tool(t, dir, tc.tool), child.Process.Pid, pidfd, w, tc.setup, 300*time.Millisecond); err == nil {
				t.Fatal("holdChild succeeded")
			}
			w.Close()
			done := make(chan error, 1)
			go func() { done <- child.Wait() }()
			var err error
			select {
			case err = <-done:
			case <-time.After(2 * time.Second):
				child.Process.Kill()
				<-done
				t.Fatal("The child still runs")
			}
			var exit *exec.ExitError
			if !errors.As(err, &exit) || exit.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
				t.Errorf("Child ended with %v, not killed", err)
			}
			if _, err := os.Stat(filepath.Join(dir, "released")); err == nil {
				t.Error("The child went on")
			}
		})
	}
}

// A bwrap of the test's with a hold: as fakeBwrap, and its child waits on fd 24 as bwrap's does, then records in
// dir/released whether it got the byte (0) or EOF (1)
func fakeHoldBwrap(t *testing.T, dir string) string {
	t.Helper()
	p := filepath.Join(dir, "bwrap")
	script := `#!/bin/sh
echo "$@" >` + dir + `/args
bash -c 'read -r -u 24 l; echo "released $?" >` + dir + `/released' 20>&- 21<&- & child=$!
printf '{"child-pid": %d}' "$child" >&20
exec 20>&- 24<&-
read -r line <&21
wait "$child"
`
	if err := os.WriteFile(p, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	return p
}

// Mode parent with --hold: bwrap gets --block-fd 24, and its child goes on once sandbox-hold, asked with its pid,
// answered
func TestBwrapHold(t *testing.T) {
	dir := t.TempDir()
	hold := recorder(t, dir, "sandbox-hold", "0")
	if err := launch(t, dir, fakeHoldBwrap(t, dir), recorder(t, dir, "newuidmap", "0"), " --hold="+hold); err != nil {
		t.Fatal(err)
	}
	read := func(name string) string {
		data, _ := os.ReadFile(filepath.Join(dir, name))
		return strings.TrimSpace(string(data))
	}
	if got := read("args"); got != "--unshare-user --info-fd 20 --userns-block-fd 21 --block-fd 24 --die-with-parent -- app" {
		t.Errorf("bwrap's arguments: %q", got)
	}
	if read("released") != "released 0" {
		t.Errorf("The child: %q, want the byte", read("released"))
	}
	if asked := read("sandbox-hold.log"); asked == "" || read("newuidmap.log") == "" {
		t.Errorf("sandbox-hold asked %q, before or without the maps", asked)
	}
}

// L12, KillBeforeRelease: sandbox-hold refusing takes the child and bwrap down; the child never goes on
func TestBwrapHoldRefused(t *testing.T) {
	dir := t.TempDir()
	hold := recorder(t, dir, "sandbox-hold", "1")
	err := launch(t, dir, fakeHoldBwrap(t, dir), recorder(t, dir, "newuidmap", "0"), " --hold="+hold)
	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.ExitCode() != -1 {
		t.Errorf("bwrap ended with %v, not killed", err)
	}
	time.Sleep(100 * time.Millisecond)
	if _, err := os.Stat(filepath.Join(dir, "released")); err == nil {
		t.Error("The child went on")
	}
}
