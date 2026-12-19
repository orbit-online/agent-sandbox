package main

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mounts"
)

// S11: a ceiling root may lie where the sandbox writes. Swapped for a link, it fails a path beneath it, and as the path
// asked for it is granted as the link
func TestAttackRootSwap(t *testing.T) {
	ws, secret := t.TempDir(), t.TempDir()
	if err := os.WriteFile(filepath.Join(secret, "key"), []byte("SECRET"), 0o600); err != nil {
		t.Fatal(err)
	}
	root := filepath.Join(ws, "proj")
	b, _, _ := sandboxC(t, "allow", "allow")
	c := folders(t, `{"path": "`+root+`"}`)
	b.caps[c.id()] = c
	if err := os.Symlink(secret, root); err != nil {
		t.Fatal(err)
	}
	if g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+root+`/key"}`, "PT1H")); err == nil ||
		!strings.Contains(err.Error(), root+" is a link") {
		t.Errorf("Mounted %s through a link in place of the ceiling root: %v", g.Source, err)
	}
	g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+root+`"}`, "PT1H"))
	if err != nil {
		t.Fatal(err)
	}
	grantedLink(t, b, g, secret)
}

// S11: a link beneath the root to a denied directory fails a path through it, and is granted as the link
func TestAttackDeniedLink(t *testing.T) {
	root := t.TempDir()
	state := filepath.Join(root, "state")
	for _, d := range []string{filepath.Join(root, "ws"), filepath.Join(state, "inner")} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink("../state", filepath.Join(root, "ws", "x")); err != nil {
		t.Fatal(err)
	}
	b, _, _ := sandboxC(t, "allow", "allow")
	b.cfg.Denied = []string{state}
	c := folders(t, `{"path": "`+root+`", "rw": true}`)
	b.caps[c.id()] = c
	if g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+root+`/ws/x/inner", "ro": false}`,
		"PT1H")); err == nil {
		t.Errorf("Mounted %s, in a denied directory, through a link", g.Source)
	}
	g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+root+`/ws/x", "ro": false}`, "PT1H"))
	if err != nil {
		t.Fatal(err)
	}
	grantedLink(t, b, g, "../state")
}

// S11's flags: nosuid on every grant, nodev on all but a device node
func TestFolderFlags(t *testing.T) {
	file := filepath.Join(t.TempDir(), "file")
	if err := os.WriteFile(file, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	b, _, _ := sandboxC(t, "allow", "allow")
	for src, nodev := range map[string]bool{file: true, "/dev/null": false} {
		c := folders(t, `{"path": "`+src+`", "rw": true}`)
		b.caps[c.id()] = c
		g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+src+`", "ro": false}`, "PT1H"))
		if err != nil {
			t.Fatal(err)
		}
		info, _ := os.ReadFile(fmt.Sprintf("/proc/%d/mountinfo", b.sb.pid))
		for _, line := range strings.Split(string(info), "\n") {
			if f := strings.Fields(line); len(f) > 5 && f[4] == g.Path {
				opts := strings.Split(f[5], ",")
				if !slices.Contains(opts, "nosuid") || slices.Contains(opts, "nodev") != nodev {
					t.Errorf("%s is mounted %s", src, f[5])
				}
			}
		}
	}
}

// grantedLink checks that g is mounted in the sandbox as a link to target
func grantedLink(t *testing.T, b *broker, g *grant, target string) {
	t.Helper()
	inside := fmt.Sprintf("/proc/%d/root%s", b.sb.pid, g.Path)
	if got, err := os.Readlink(inside); err != nil || got != target {
		t.Errorf("The grant at %s is %q, %v, want a link to %s", g.Path, got, err, target)
	}
}

func TestDeniedThroughLink(t *testing.T) {
	root, elsewhere := t.TempDir(), t.TempDir()
	state := filepath.Join(root, "state")
	if err := os.MkdirAll(filepath.Join(state, "inner"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(state, filepath.Join(elsewhere, "state")); err != nil {
		t.Fatal(err)
	}
	b, _, _ := sandboxC(t, "allow", "allow")
	denied, err := mounts.CheckDenied([]string{filepath.Join(elsewhere, "state")}) // lexically unrelated to root
	if err != nil {
		t.Fatal(err)
	}
	b.cfg.Denied = denied
	c := folders(t, `{"path": "`+root+`"}`)
	b.caps[c.id()] = c
	for _, p := range []string{state + "/inner", root} {
		if g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+p+`"}`, "PT1H")); err == nil {
			t.Errorf("Mounted %s, which is or holds a denied directory", g.Source)
		}
	}
}
