package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mounts"
	"golang.org/x/sys/unix"
)

// hostNs runs the test again in a user and mount namespace of its own, the host of the sandbox stand-in, where it may
// mount inside the folders it grants. It reports whether the caller is that run
func hostNs(t *testing.T) bool {
	t.Helper()
	if os.Getenv("BROKER_HOST_NS") == t.Name() {
		// Shared, as systemd makes the host's mounts
		if err := unix.Mount("", "/", "", unix.MS_REC|unix.MS_SHARED, ""); err != nil {
			t.Fatal(err)
		}
		return true
	}
	cmd := exec.Command("/proc/self/exe", "-test.run", "^"+t.Name()+"$", "-test.v")
	cmd.Env = append(os.Environ(), "BROKER_HOST_NS="+t.Name())
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Cloneflags:  syscall.CLONE_NEWUSER | syscall.CLONE_NEWNS,
		UidMappings: []syscall.SysProcIDMap{{ContainerID: os.Getuid(), HostID: os.Getuid(), Size: 1}},
		GidMappings: []syscall.SysProcIDMap{{ContainerID: os.Getgid(), HostID: os.Getgid(), Size: 1}},
		AmbientCaps: []uintptr{unix.CAP_SYS_ADMIN},
	}
	out, err := cmd.CombinedOutput()
	if err != nil || !strings.Contains(string(out), "--- PASS: "+t.Name()) {
		t.Errorf("In a namespace of its own: %v\n%s", err, out)
	}
	return false
}

// mountTmpfs mounts a tmpfs at dir holding a file named file with its name as its content
func mountTmpfs(t *testing.T, dir, file string) {
	t.Helper()
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := unix.Mount("tmpfs", dir, "tmpfs", 0, ""); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { unix.Unmount(dir, unix.MNT_DETACH) })
	if err := os.WriteFile(filepath.Join(dir, file), []byte(file), 0o600); err != nil {
		t.Fatal(err)
	}
}

// mountsAt lists the mount options of the sandbox's mounts at path or below it, by mount point
func mountsAt(b *broker, path string) map[string][]string {
	info, _ := os.ReadFile(fmt.Sprintf("/proc/%d/mountinfo", b.sb.pid))
	at := map[string][]string{}
	for _, line := range strings.Split(string(info), "\n") {
		if f := strings.Fields(line); len(f) > 5 && (f[4] == path || strings.HasPrefix(f[4], path+"/")) {
			at[f[4]] = strings.Split(f[5], ",")
		}
	}
	return at
}

// S11, P5: a mount inside a granted folder comes along with the flags of the grant, a holder on it is found, and the
// revoke takes it too
func TestFolderSubmount(t *testing.T) {
	if !hostNs(t) {
		return
	}
	src := t.TempDir()
	mountTmpfs(t, filepath.Join(src, "sub"), "inner")
	b, stdin, out := sandboxC(t, "allow")
	c := folders(t, `{"path": "`+src+`", "rw": true}`)
	b.caps[c.id()] = c
	g := grantFolder(t, b, c, src, true)
	inside := fmt.Sprintf("/proc/%d/root%s/sub", b.sb.pid, g.Path)
	if data, err := os.ReadFile(inside + "/inner"); err != nil || string(data) != "inner" {
		t.Fatalf("The mount inside the folder, in the sandbox: %q, %v", data, err)
	}
	if err := os.WriteFile(inside+"/new", nil, 0o600); !errors.Is(err, unix.EROFS) {
		t.Errorf("Writing to the mount inside a read-only grant: %v", err)
	}
	opts := mountsAt(b, g.Path)[g.Path+"/sub"]
	for _, opt := range []string{"ro", "nodev", "nosuid"} {
		if !slices.Contains(opts, opt) {
			t.Errorf("The mount inside is mounted without %s: %v", opt, opts)
		}
	}
	pid := threadHold(t, stdin, out, g.Path, g.Path+"/sub", "cwd")
	holders, err := b.revoke(g.ID)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.ContainsFunc(holders, func(h mounts.Holder) bool { return h.Pid == pid && !h.Possible }) {
		t.Errorf("Holders %+v, want %d, whose working directory is on the mount inside", holders, pid)
	}
	if left := mountsAt(b, g.Path); len(left) != 0 {
		t.Errorf("Left in the sandbox after the revoke: %v", left)
	}
}

// P5: the end of a lease detaches the mount inside the folder too, and records its holder
func TestFolderSubmountLeaseEnds(t *testing.T) {
	if !hostNs(t) {
		return
	}
	src := t.TempDir()
	mountTmpfs(t, filepath.Join(src, "sub"), "inner")
	b, stdin, out := sandboxC(t, "allow")
	clk := newFakeClock()
	b.clock = clk
	c := folders(t, `{"path": "`+src+`"}`)
	b.caps[c.id()] = c
	g := grantFolder(t, b, c, src, true)
	pid := threadHold(t, stdin, out, g.Path, g.Path+"/sub", "cwd")
	clk.advance(2 * time.Hour)
	waitUntil(t, "the lease's end", func() bool {
		return slices.ContainsFunc(b.heldViews(), func(h held) bool {
			return h.Grant == g.ID && slices.ContainsFunc(h.Holders, func(p mounts.Holder) bool { return p.Pid == pid })
		})
	})
	if left := mountsAt(b, g.Path); len(left) != 0 {
		t.Errorf("Left in the sandbox after the lease ended: %v", left)
	}
}

// S11: a path beneath the ceiling root on another mount is granted
func TestFolderOnSubmount(t *testing.T) {
	if !hostNs(t) {
		return
	}
	src := t.TempDir()
	mountTmpfs(t, filepath.Join(src, "sub"), "inner")
	b, _, _ := sandboxC(t, "allow")
	c := folders(t, `{"path": "`+src+`"}`)
	b.caps[c.id()] = c
	g := grantFolder(t, b, c, filepath.Join(src, "sub"), true)
	inside := fmt.Sprintf("/proc/%d/root%s", b.sb.pid, g.Path)
	if data, err := os.ReadFile(inside + "/inner"); err != nil || string(data) != "inner" {
		t.Errorf("The folder on another mount, in the sandbox: %q, %v", data, err)
	}
}
