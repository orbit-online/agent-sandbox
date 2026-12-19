package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/hostsock"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mounts"
	"golang.org/x/sys/unix"
)

func folders(t *testing.T, sources string) *capability {
	t.Helper()
	var src []mounts.Source
	if err := json.Unmarshal([]byte("["+sources+"]"), &src); err != nil {
		t.Fatal(err)
	}
	c, err := foldersCap(src)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func sandboxC(t *testing.T, answers ...string) (*broker, io.WriteCloser, *bufio.Reader) {
	t.Helper()
	b, _ := testBroker(t, answers...)
	stdin, out := standIn(t, b)
	if err := b.shareFrom(peerAt(t, b.sb.pid)); err != nil {
		t.Fatal(err)
	}
	return b, stdin, out
}

func standIn(t *testing.T, b *broker) (io.WriteCloser, *bufio.Reader) {
	t.Helper()
	if err := os.MkdirAll(b.cfg.GrantDir, 0o700); err != nil {
		t.Fatal(err)
	}
	inside := filepath.Join(t.TempDir(), "permissions")
	if err := os.Mkdir(inside, 0o700); err != nil {
		t.Fatal(err)
	}
	b.cfg.SandboxGrantDir = inside
	cmd := exec.Command("/proc/self/exe")
	cmd.Env = append(os.Environ(), "BROKER_TEST=bind", "MOUNT_FROM="+b.cfg.GrantDir, "MOUNT_AT="+inside)
	cmd.SysProcAttr = &syscall.SysProcAttr{
		// The ids of the user map to themselves, as in the sandbox, so the helpers keep their capabilities through the
		// exec of nsenter only as ambient ones (--keep-caps). A uts namespace of its own for the helpers to join, as
		// the sandbox has. The child keeps CAP_SYS_ADMIN the same way for its bind mount, and its children
		// CAP_SYS_CHROOT for a holder by its root.
		Cloneflags:  syscall.CLONE_NEWUSER | syscall.CLONE_NEWNS | syscall.CLONE_NEWUTS,
		UidMappings: []syscall.SysProcIDMap{{ContainerID: os.Getuid(), HostID: os.Getuid(), Size: 1}},
		GidMappings: []syscall.SysProcIDMap{{ContainerID: os.Getgid(), HostID: os.Getgid(), Size: 1}},
		AmbientCaps: []uintptr{unix.CAP_SYS_ADMIN, unix.CAP_SYS_CHROOT},
	}
	stdin, _ := cmd.StdinPipe()
	stdoutPipe, _ := cmd.StdoutPipe()
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { stdin.Close(); cmd.Wait() })
	out := bufio.NewReader(stdoutPipe)
	if line, _ := out.ReadString('\n'); line != "ready\n" {
		t.Fatalf("Sandbox stand-in: %q", line)
	}
	fd, err := unix.PidfdOpen(cmd.Process.Pid, 0)
	if err != nil {
		t.Fatal(err)
	}
	b.sb = pinned(t, cmd.Process.Pid, fd)
	return stdin, out
}

func TestFolder(t *testing.T) {
	src := t.TempDir()
	if err := os.WriteFile(filepath.Join(src, "file"), []byte("notes"), 0o600); err != nil {
		t.Fatal(err)
	}
	b, hold, held := sandboxC(t, "allow")
	c := folders(t, `{"path": "`+src+`"}`)
	b.caps[c.id()] = c

	g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+src+`"}`, "PT1H"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(g.Summary, strconv.Quote(src)+", read-only") || g.Source != src {
		t.Errorf("Grant %+v", g)
	}
	inside := fmt.Sprintf("/proc/%d/root%s", b.sb.pid, g.Path)
	if data, err := os.ReadFile(inside + "/file"); err != nil || string(data) != "notes" {
		t.Fatalf("In the sandbox: %q, %v", data, err)
	}
	if err := os.WriteFile(inside+"/new", nil, 0o600); !errors.Is(err, unix.EROFS) {
		t.Errorf("Writing to a read-only grant: %v", err)
	}
	info, _ := os.ReadFile(fmt.Sprintf("/proc/%d/mountinfo", b.sb.pid))
	for _, line := range strings.Split(string(info), "\n") {
		if f := strings.Fields(line); len(f) > 5 && f[4] == g.Path {
			for _, opt := range []string{"ro", "nodev", "nosuid"} {
				if !slices.Contains(strings.Split(f[5], ","), opt) {
					t.Errorf("Mounted without %s: %s", opt, line)
				}
			}
		}
	}
	if entries, _ := os.ReadDir(filepath.Join(b.cfg.GrantDir, g.ID)); len(entries) != 0 {
		t.Errorf("The mount reached the host: %v", entries)
	}

	fmt.Fprintf(hold, "hold %s\n", g.Path)
	var holderPid int
	if _, err := fmt.Fscan(held, &holderPid); err != nil || holderPid <= 0 {
		t.Fatalf("Holder: %d, %v", holderPid, err)
	}
	holders, err := b.revoke(g.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(holders) != 1 || holders[0].Pid != holderPid {
		t.Errorf("Holders %+v, want %d", holders, holderPid)
	}
	if _, err := os.Stat(inside + "/file"); err == nil {
		t.Error("Still mounted after the revoke")
	}
	if _, err := os.Lstat(filepath.Join(b.cfg.GrantDir, g.ID)); err == nil {
		t.Error("The mountpoint is left")
	}
	start, _ := mounts.StartTime(os.Getpid())
	if err := b.endHolders([]mounts.Holder{{Pid: os.Getpid(), Start: start}}); err == nil {
		t.Error("Ended a process outside the sandbox")
	}
	if err := b.endHeld(g.ID); err != nil {
		t.Error(err)
	}
}

func TestFolderLinkOut(t *testing.T) {
	src, outside := t.TempDir(), t.TempDir()
	if err := os.Symlink(outside, filepath.Join(src, "out")); err != nil {
		t.Fatal(err)
	}
	b, _, _ := sandboxC(t, "allow")
	c := folders(t, `{"path": "`+src+`"}`)
	b.caps[c.id()] = c
	if g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+src+`/out/x"}`, "PT1H")); err == nil {
		t.Errorf("Followed a link out of the ceiling: %+v", g)
	}
	if entries, _ := os.ReadDir(b.cfg.GrantDir); len(entries) != 0 {
		t.Errorf("Mountpoint left after a failed grant: %v", entries)
	}
}

func TestFolderOutsideCeiling(t *testing.T) {
	b, f := testBroker(t)
	b.shared = true
	c := folders(t, `{"path": "/srv/notes"}`)
	b.caps[c.id()] = c
	if _, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "/etc"}`, "PT1H")); err == nil || f.count() != 0 {
		t.Errorf("Outside the ceiling: %v, asked %d times", err, f.count())
	}
	if _, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "/srv/notes", "ro": false}`, "PT1H")); err == nil || f.count() != 0 {
		t.Errorf("Read-write where the ceiling says read-only: %v, asked %d times", err, f.count())
	}
}

func TestAdoptShared(t *testing.T) {
	src := t.TempDir()
	b, _, _ := sandboxC(t)
	c := folders(t, `{"path": "`+src+`"}`)
	f := &fakeAsker{answers: []string{"allow"}}
	again, err := newBroker(b.cfg, map[string]*capability{c.id(): c}, b.sb, f.ask)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { again.endAll("test over") })
	again.adoptShared()
	g, err := again.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+src+`"}`, "PT1H"))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(fmt.Sprintf("/proc/%d/root%s", b.sb.pid, g.Path)); err != nil {
		t.Error(err)
	}
}

func TestCleanup(t *testing.T) {
	log := fakeSystemd(t)
	src := t.TempDir()
	if err := os.WriteFile(filepath.Join(src, "file"), []byte("notes"), 0o600); err != nil {
		t.Fatal(err)
	}
	b, _, _ := sandboxC(t, "allow")
	b.cfg.Sandbox = "work"
	c := folders(t, `{"path": "`+src+`"}`)
	b.caps[c.id()] = c
	g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+src+`"}`, "PT1H"))
	if err != nil {
		t.Fatal(err)
	}
	inside := fmt.Sprintf("/proc/%d/root%s/file", b.sb.pid, g.Path)
	if _, err := os.Stat(inside); err != nil {
		t.Fatal(err)
	}
	lock := filepath.Join(lockDir(), "x")
	if err := os.MkdirAll(filepath.Dir(lock), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(lock, []byte("work\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := hostsock.Listen(b.cfg.GrantDir, socketsDir+"/echo"); err != nil {
		t.Fatal(err)
	}
	// cleanup knows nothing of b: it finds the grants in the sandbox and on the host
	cleanup(b.cfg, b.sb, realClock{})
	if _, err := os.Stat(inside); err == nil {
		t.Error("The folder grant is still mounted")
	}
	if _, err := os.Lstat(filepath.Join(b.cfg.GrantDir, g.ID)); err == nil {
		t.Error("Its mountpoint is left")
	}
	if _, err := os.Stat(lock); err == nil {
		t.Error("The launcher's lock is left")
	}
	if data, _ := os.ReadFile(log); !strings.Contains(string(data), "systemctl --user stop perm-work_*") {
		t.Errorf("Call units not stopped:\n%s", data)
	}
	if _, err := os.Lstat(filepath.Join(b.cfg.GrantDir, socketsDir)); err == nil {
		t.Error("The host sockets' addresses are left")
	}
	if err := os.Mkdir(filepath.Join(b.cfg.GrantDir, "stale"), 0o700); err != nil {
		t.Fatal(err)
	}
	cleanup(b.cfg, nil, realClock{})
	if _, err := os.Lstat(filepath.Join(b.cfg.GrantDir, "stale")); err == nil {
		t.Error("A stale mountpoint is left")
	}
}

func TestShareOnce(t *testing.T) {
	b, _, _ := sandboxC(t)
	if err := b.shareFrom(peerAt(t, b.sb.pid)); err == nil {
		t.Error("share served twice")
	}
}

// The sandbox chooses how long the scan of holders takes, so the detach comes first
func TestDetachFirst(t *testing.T) {
	src := t.TempDir()
	if err := os.WriteFile(filepath.Join(src, "file"), []byte("notes"), 0o600); err != nil {
		t.Fatal(err)
	}
	b, _, _ := sandboxC(t, "allow")
	c := folders(t, `{"path": "`+src+`"}`)
	b.caps[c.id()] = c
	g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+src+`"}`, "PT1H"))
	if err != nil {
		t.Fatal(err)
	}
	inside := fmt.Sprintf("/proc/%d/root%s/file", b.sb.pid, g.Path)
	scanned := false
	mounts.ScanStarts = func() {
		scanned = true
		if _, err := os.Stat(inside); err == nil {
			t.Error("Still mounted when the holders' scan started")
		}
	}
	t.Cleanup(func() { mounts.ScanStarts = func() {} })
	if _, err := b.revoke(g.ID); err != nil {
		t.Fatal(err)
	}
	if !scanned {
		t.Error("No holders' scan")
	}
}
