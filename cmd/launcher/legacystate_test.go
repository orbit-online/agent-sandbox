package main

import (
	"encoding/json"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

type legacy struct {
	t        *testing.T
	cfg      *config
	old      string
	warnings chan []warning
}

// data holds a ' to check the quoting of the commands in the messages
func newLegacy(t *testing.T, sandbox string) *legacy {
	t.Helper()
	data := filepath.Join(t.TempDir(), "it's data")
	if err := os.Mkdir(data, 0o700); err != nil {
		t.Fatal(err)
	}
	runtime := t.TempDir()
	t.Setenv("XDG_RUNTIME_DIR", runtime)
	l := &legacy{t: t, cfg: &config{Unit: "a.service", StateDir: filepath.Join(data, "agent-sandbox", sandbox)},
		old: filepath.Join(data, sandbox), warnings: make(chan []warning, 4)}
	if err := os.MkdirAll(filepath.Dir(warnSocket(l.cfg.Unit)), 0o700); err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("unix", warnSocket(l.cfg.Unit))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			data, _ := io.ReadAll(c)
			var ws []warning
			json.Unmarshal(data, &ws)
			l.warnings <- ws
			c.Close()
		}
	}()
	return l
}

func (l *legacy) warned() string {
	select {
	case ws := <-l.warnings:
		if len(ws) != 1 || ws[0].Detail != "" {
			l.t.Errorf("Warnings %+v, want one without a detail", ws)
		}
		return ws[0].Text
	default:
		return ""
	}
}

func (l *legacy) write(path, content string) {
	l.t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		l.t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		l.t.Fatal(err)
	}
}

func (l *legacy) read(path string) string {
	l.t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		l.t.Error(err)
	}
	return string(data)
}

func (l *legacy) missing(path string) {
	l.t.Helper()
	if _, err := os.Lstat(path); !os.IsNotExist(err) {
		l.t.Errorf("%s: %v, want it missing", path, err)
	}
}

// The command the message ends on, run as the user would
func (l *legacy) runCommand(msg string) {
	l.t.Helper()
	_, cmd, ok := strings.Cut(msg, "start again: ")
	if !ok {
		l.t.Fatalf("No command in %q", msg)
	}
	if out, err := exec.Command("sh", "-c", cmd).CombinedOutput(); err != nil {
		l.t.Fatalf("%s: %v: %s", cmd, err, out)
	}
}

func TestLegacyStateMoved(t *testing.T) {
	l := newLegacy(t, "app-work")
	l.write(filepath.Join(l.old, "home/notes"), "kept")
	store := filepath.Join(l.old, "nix/store")
	if err := os.MkdirAll(store, 0o755); err != nil {
		t.Fatal(err)
	}
	id := devIno(store)
	l.write(filepath.Join(l.old, "nix-store.id"), id+"\n")
	if err := moveLegacyState(l.cfg); err != nil {
		t.Fatal(err)
	}
	l.missing(l.old)
	if got := l.read(filepath.Join(l.cfg.StateDir, "home/notes")); got != "kept" {
		t.Errorf("home/notes is %q", got)
	}
	// syncStore keeps the store only while its device and inode match the record
	if got := devIno(filepath.Join(l.cfg.StateDir, "nix/store")); got != id ||
		l.read(filepath.Join(l.cfg.StateDir, "nix-store.id")) != id+"\n" {
		t.Errorf("The store is %s, recorded %s", got, id)
	}
	if fi, err := os.Stat(filepath.Dir(l.cfg.StateDir)); err != nil || fi.Mode().Perm() != 0o700 {
		t.Errorf("The parent: %v, %v", fi.Mode(), err)
	}
	want := "The state of the sandbox moved from " + l.old + " to " + l.cfg.StateDir + "."
	if got := l.warned(); got != want {
		t.Errorf("Warned %q, want %q", got, want)
	}
	if err := moveLegacyState(l.cfg); err != nil || l.warned() != "" {
		t.Errorf("Again: %v", err)
	}
}

func TestLegacyStateBoth(t *testing.T) {
	l := newLegacy(t, "app")
	l.write(filepath.Join(l.old, "home/notes"), "old")
	l.write(filepath.Join(l.cfg.StateDir, "home/notes"), "new")
	if err := moveLegacyState(l.cfg); err != nil {
		t.Fatal(err)
	}
	if o, n := l.read(filepath.Join(l.old, "home/notes")), l.read(filepath.Join(l.cfg.StateDir, "home/notes")); o != "old" ||
		n != "new" {
		t.Errorf("Old %q, new %q", o, n)
	}
	if got := l.warned(); !strings.Contains(got, l.old+", where it was kept before, exists too") ||
		!strings.Contains(got, "keeps its state in "+l.cfg.StateDir+" now") {
		t.Errorf("Warned %q", got)
	}
}

func TestLegacyStateLinkedToNew(t *testing.T) {
	l := newLegacy(t, "app")
	l.write(filepath.Join(l.cfg.StateDir, "home/notes"), "new")
	if err := os.Symlink(l.cfg.StateDir, l.old); err != nil {
		t.Fatal(err)
	}
	if err := moveLegacyState(l.cfg); err != nil {
		t.Fatal(err)
	}
	if got := l.warned(); got != "" {
		t.Errorf("Warned %q", got)
	}
}

func TestLegacyStateLink(t *testing.T) {
	l := newLegacy(t, "app")
	elsewhere := filepath.Join(filepath.Dir(l.old), "elsewhere")
	l.write(filepath.Join(elsewhere, "home/notes"), "kept")
	if err := os.Symlink("elsewhere", l.old); err != nil {
		t.Fatal(err)
	}
	err := moveLegacyState(l.cfg)
	if err == nil || !strings.Contains(err.Error(), l.old+", where it was kept before, is a link to "+elsewhere) {
		t.Fatalf("Got %v", err)
	}
	if target, _ := os.Readlink(l.old); target != "elsewhere" {
		t.Errorf("The link points to %q", target)
	}
	l.missing(l.cfg.StateDir)
	l.runCommand(err.Error())
	l.missing(l.old)
	if got := l.read(filepath.Join(l.cfg.StateDir, "home/notes")); got != "kept" {
		t.Errorf("home/notes is %q after the command", got)
	}
}

// Only a directory with a home/ is the state of a sandbox
func TestLegacyStateNotState(t *testing.T) {
	for name, plant := range map[string]func(l *legacy) error{
		"file":     func(l *legacy) error { return os.WriteFile(l.old, []byte("x"), 0o644) },
		"dangling": func(l *legacy) error { return os.Symlink("nowhere", l.old) },
		"no home":  func(l *legacy) error { return os.MkdirAll(filepath.Join(l.old, "config"), 0o755) },
		"home a file": func(l *legacy) error {
			if err := os.Mkdir(l.old, 0o755); err != nil {
				return err
			}
			return os.WriteFile(filepath.Join(l.old, "home"), nil, 0o644)
		},
		"no home beside the new": func(l *legacy) error {
			if err := os.MkdirAll(filepath.Join(l.cfg.StateDir, "home"), 0o755); err != nil {
				return err
			}
			return os.MkdirAll(filepath.Join(l.old, "config"), 0o755)
		},
	} {
		t.Run(name, func(t *testing.T) {
			l := newLegacy(t, "app")
			if err := plant(l); err != nil {
				t.Fatal(err)
			}
			_, newErr := os.Lstat(l.cfg.StateDir)
			if err := moveLegacyState(l.cfg); err != nil {
				t.Fatal(err)
			}
			if _, err := os.Lstat(l.old); err != nil {
				t.Error(err)
			}
			if _, err := os.Lstat(l.cfg.StateDir); (err == nil) != (newErr == nil) {
				t.Errorf("The new state dir: %v, before %v", err, newErr)
			}
			if got := l.warned(); got != "" {
				t.Errorf("Warned %q", got)
			}
		})
	}
}

func TestLegacyStateNone(t *testing.T) {
	l := newLegacy(t, "app")
	if err := moveLegacyState(l.cfg); err != nil {
		t.Fatal(err)
	}
	l.missing(filepath.Dir(l.cfg.StateDir))
	if got := l.warned(); got != "" {
		t.Errorf("Warned %q", got)
	}
}

// Its path of before is the parent of every state dir
func TestLegacyStateNamedAsRoot(t *testing.T) {
	l := newLegacy(t, "agent-sandbox")
	l.write(filepath.Join(l.old, "home/notes"), "home")
	l.write(filepath.Join(l.old, "other/home/notes"), "other")
	if err := moveLegacyState(l.cfg); err != nil {
		t.Fatal(err)
	}
	l.missing(l.cfg.StateDir)
	if got := l.read(filepath.Join(l.old, "other/home/notes")); got != "other" {
		t.Errorf("other/home/notes is %q", got)
	}
}

func TestLegacyStateRenameFails(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root renames without the write permission")
	}
	l := newLegacy(t, "app")
	l.write(filepath.Join(l.old, "home/notes"), "kept")
	if err := os.Mkdir(filepath.Dir(l.cfg.StateDir), 0o700); err != nil {
		t.Fatal(err)
	}
	data := filepath.Dir(l.old)
	if err := os.Chmod(data, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(data, 0o700) })
	err := moveLegacyState(l.cfg)
	want := "The sandbox keeps its state in " + l.cfg.StateDir + " now, and the launcher couldn't move it there from " +
		l.old + ": permission denied. Move it, then start again: mkdir -p "
	if err == nil || !strings.HasPrefix(err.Error(), want) {
		t.Fatalf("Got %v, want it to start with %q", err, want)
	}
	l.missing(l.cfg.StateDir)
	if got := l.read(filepath.Join(l.old, "home/notes")); got != "kept" {
		t.Errorf("home/notes is %q", got)
	}
	if got := l.warned(); got != "" {
		t.Errorf("Warned %q", got)
	}
	os.Chmod(data, 0o700)
	l.runCommand(err.Error())
	l.missing(l.old)
	if got := l.read(filepath.Join(l.cfg.StateDir, "home/notes")); got != "kept" {
		t.Errorf("home/notes is %q after the command", got)
	}
}

// tmp-scratchpad goes, whether the state moved with it or was in place, without following a link in it
func TestLegacyScratchpadRemoved(t *testing.T) {
	l := newLegacy(t, "app-work")
	outside := filepath.Join(t.TempDir(), "outside")
	l.write(outside, "kept")
	l.write(filepath.Join(l.old, "home/notes"), "kept")
	l.write(filepath.Join(l.old, "tmp-scratchpad/a/session"), "gone")
	if err := os.Symlink(filepath.Dir(outside), filepath.Join(l.old, "tmp-scratchpad/a/link")); err != nil {
		t.Fatal(err)
	}
	if err := legacyState(l.cfg); err != nil {
		t.Fatal(err)
	}
	l.warned()
	l.missing(filepath.Join(l.cfg.StateDir, "tmp-scratchpad"))
	if l.read(outside) != "kept" || l.read(filepath.Join(l.cfg.StateDir, "home/notes")) != "kept" {
		t.Error("Removed more than tmp-scratchpad")
	}
	l.write(filepath.Join(l.cfg.StateDir, "tmp-scratchpad/session"), "gone")
	if err := legacyState(l.cfg); err != nil || l.warned() != "" {
		t.Errorf("In place: %v", err)
	}
	l.missing(filepath.Join(l.cfg.StateDir, "tmp-scratchpad"))
}

// Folders of the user without write or search bits, as in unpacked image layers, are removed. A link in the tree is
// removed, and its target and the mode of it stay
func TestLegacyScratchpadReadOnly(t *testing.T) {
	l := newLegacy(t, "app")
	outside := filepath.Join(t.TempDir(), "outside")
	l.write(filepath.Join(outside, "file"), "kept")
	if err := os.Chmod(outside, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(outside, 0o700) })
	root := filepath.Join(l.cfg.StateDir, "tmp-scratchpad")
	l.write(filepath.Join(root, "img/layer/json"), "gone")
	l.write(filepath.Join(root, "img/closed/json"), "gone")
	if err := os.Symlink(outside, filepath.Join(root, "img/link")); err != nil {
		t.Fatal(err)
	}
	for _, d := range []string{"img/layer", "img/closed", "img"} {
		mode := os.FileMode(0o555)
		if d == "img/closed" {
			mode = 0
		}
		if err := os.Chmod(filepath.Join(root, d), mode); err != nil {
			t.Fatal(err)
		}
	}
	t.Cleanup(func() {
		for _, d := range []string{"img", "img/layer", "img/closed"} {
			os.Chmod(filepath.Join(root, d), 0o700)
		}
	})
	if err := legacyState(l.cfg); err != nil {
		t.Fatal(err)
	}
	if got := l.warned(); got != "" {
		t.Errorf("Warned %q", got)
	}
	l.missing(root)
	fi, err := os.Stat(outside)
	if err != nil || fi.Mode().Perm() != 0o500 || l.read(filepath.Join(outside, "file")) != "kept" {
		t.Errorf("Target of the link changed: %v", err)
	}
}

// What the launcher can't remove warns, naming the folder, and the start goes on
func TestLegacyScratchpadStays(t *testing.T) {
	l := newLegacy(t, "app")
	root := filepath.Join(l.cfg.StateDir, "tmp-scratchpad")
	l.write(filepath.Join(root, "session"), "stays")
	if err := os.Chmod(l.cfg.StateDir, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(l.cfg.StateDir, 0o700) })
	if err := legacyState(l.cfg); err != nil {
		t.Fatal(err)
	}
	if got := l.warned(); !strings.Contains(got, "couldn't remove "+root) {
		t.Errorf("Warned %q", got)
	}
}
