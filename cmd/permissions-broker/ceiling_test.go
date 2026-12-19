package main

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/orbit-online/agent-sandbox/internal/denied"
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

// S11: a link beneath the root to another sandbox's state dir fails a path through it, and is granted as the link
func TestAttackDeniedLink(t *testing.T) {
	root := t.TempDir()
	state := filepath.Join(root, "state")
	for _, d := range []string{filepath.Join(root, "ws"), filepath.Join(state, "other", "inner")} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink("../state", filepath.Join(root, "ws", "x")); err != nil {
		t.Fatal(err)
	}
	b, _, _ := sandboxC(t, "allow", "allow")
	b.cfg.Rule = denied.Rule{StateRoot: state, StateDir: state + "/own", RuntimeDir: "agent-sandbox"}
	c := folders(t, `{"path": "`+root+`", "rw": true}`)
	b.caps[c.id()] = c
	if _, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+root+`/ws/x/other/inner", "ro": false}`,
		"PT1H")); err == nil || !strings.Contains(err.Error(), root+"/ws/x is a link") {
		t.Errorf("A path in another sandbox's state dir, through a link: %v", err)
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

// The state root as the host resolves it: a path in another sandbox's state dir, or holding the state root, is never
// granted, written without the link; one in its own state dir is
func TestDeniedThroughLink(t *testing.T) {
	root, elsewhere := t.TempDir(), t.TempDir()
	state := filepath.Join(root, "state")
	for _, d := range []string{"other/inner", "own/inner"} {
		if err := os.MkdirAll(filepath.Join(state, d), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(state, filepath.Join(elsewhere, "state")); err != nil {
		t.Fatal(err)
	}
	b, _, _ := sandboxC(t, "allow", "allow")
	// Lexically unrelated to root
	link := filepath.Join(elsewhere, "state")
	b.cfg.Rule = denied.Rule{StateRoot: link, StateDir: link + "/own", RuntimeDir: "agent-sandbox"}
	c := folders(t, `{"path": "`+root+`"}`)
	b.caps[c.id()] = c
	for _, p := range []string{state + "/other/inner", root} {
		if g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+p+`"}`, "PT1H")); err == nil {
			t.Errorf("Mounted %s, which is in another sandbox's state dir or holds the state root", g.Source)
		}
	}
	if _, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+state+`/own/inner"}`, "PT1H")); err != nil {
		t.Errorf("A path in its own state dir: %v", err)
	}
}

// A grant in the sandbox's own state dir mounts it, one in another sandbox's is refused
func TestGrantStateDirs(t *testing.T) {
	root := t.TempDir()
	share := filepath.Join(root, "share")
	for _, d := range []string{"app/home", "other/home"} {
		if err := os.MkdirAll(filepath.Join(share, d), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(share, "app/home/f"), []byte("own"), 0o600); err != nil {
		t.Fatal(err)
	}
	b, _, _ := sandboxC(t, "allow", "allow")
	b.cfg.Rule = denied.Rule{StateRoot: share, StateDir: share + "/app", RuntimeDir: "agent-sandbox"}
	c := folders(t, `{"path": "`+root+`", "rw": true}`)
	b.caps[c.id()] = c
	g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+share+`/app/home", "ro": false}`, "PT1H"))
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(fmt.Sprintf("/proc/%d/root%s/f", b.sb.pid, g.Path)); string(got) != "own" {
		t.Errorf("The grant of its own state dir holds %q", got)
	}
	if _, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+share+`/other/home", "ro": false}`,
		"PT1H")); err == nil || !strings.Contains(err.Error(), "another launcher's") {
		t.Errorf("A path in another sandbox's state dir: %v", err)
	}
}
