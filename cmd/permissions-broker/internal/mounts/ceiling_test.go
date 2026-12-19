package mounts

import (
	"testing"

	"github.com/orbit-online/agent-sandbox/internal/denied"
)

func rule(root string) denied.Rule {
	return denied.Rule{StateRoot: root, StateDir: root + "/own", RuntimeDir: "agent-sandbox"}
}

func TestCheckSource(t *testing.T) {
	ceil := []Source{{Path: "/srv/notes"}, {Path: "/srv/work", RW: true}, {Path: "/srv/work/keep-ro"}, {Path: "/dev/kvm"}}
	rl := rule("/srv/work/state")
	for _, ok := range []struct {
		src       string
		ro        bool
		root, rel string
	}{
		{"/srv/notes", true, "/srv/notes", "."},
		{"/srv/notes/a/../b", true, "/srv/notes", "b"},
		{"/srv/work/x", false, "/srv/work", "x"},
		{"/srv/work/keep-ro/x", true, "/srv/work/keep-ro", "x"},
		{"/dev/kvm", true, "/dev/kvm", "."},
		{"/srv/work/state/own/x", false, "/srv/work", "state/own/x"},
	} {
		root, rel, err := CheckSource(ceil, rl, ok.src, ok.ro)
		if err != nil || root != ok.root || rel != ok.rel {
			t.Errorf("checkSource(%s) = %s, %s, %v", ok.src, root, rel, err)
		}
	}
	for _, bad := range []struct {
		src string
		ro  bool
	}{
		{"/srv/notes", false},       // read-only only
		{"/srv/notesx", true},       // not beneath, only a prefix of the name
		{"/srv/notes/../etc", true}, // out by ..
		{"srv/notes", true},         // relative
		{"/srv/work/state/x", true}, // another sandbox's state dir
		{"/srv/work/state", true},   // the state root
		{"/srv/work", true},         // holds the state root
		{"/srv", true},
		{"/srv/work/keep-ro/x", false}, // the longest source decides, and it's read-only
	} {
		if _, _, err := CheckSource(ceil, rl, bad.src, bad.ro); err == nil {
			t.Errorf("checkSource(%s, ro=%v) accepted", bad.src, bad.ro)
		}
	}
}

func TestCheckSources(t *testing.T) {
	if err := CheckSources([]Source{{Path: "/"}, {Path: "/srv/*/app"}, {Path: "/srv/a*b"}}); err != nil {
		t.Errorf("checkSources: %v", err)
	}
	for _, bad := range []string{"", "srv", "/srv/", "/srv/../x", "/srv//x", "/srv/*/a/*", "/srv/a?", "/srv/[ab]"} {
		if err := CheckSources([]Source{{Path: bad}}); err == nil {
			t.Errorf("checkSources accepted %q", bad)
		}
	}
}

func TestCheckSourceGlob(t *testing.T) {
	ceil := []Source{{Path: "/srv"}, {Path: "/srv/*/app", RW: true}, {Path: "/srv/b/app"}, {Path: "/srv/ab*ba/c", RW: true},
		{Path: "/srv/.*/app", RW: true}}
	rl := rule("/srv/d/app/state")
	for _, ok := range []struct {
		src       string
		ro        bool
		root, rel string
	}{
		{"/srv/a/app", false, "/srv/a/app", "."},
		{"/srv/a/app/x/y", false, "/srv/a/app", "x/y"},
		{"/srv/a/apps", true, "/srv", "a/apps"},        // a name matched whole, not as a prefix
		{"/srv/a", true, "/srv", "a"},                  // above the match: the plain source
		{"/srv/b/app/x", true, "/srv/b/app", "x"},      // the source without a * wins the same root
		{"/srv/abba/c", false, "/srv/abba/c", "."},     // * matching nothing
		{"/srv/abxba/c/x", false, "/srv/abxba/c", "x"}, // and part of a name
		{"/srv/.h/app", false, "/srv/.h/app", "."},     // a pattern's leading dot matches a hidden name
		{"/srv/a/../c/app", false, "/srv/c/app", "."},  // cleaned first
		{"/srv/d/app/x", false, "/srv/d/app", "x"},     // beside the state root
		{"/srv/.h/apps", true, "/srv", ".h/apps"},      // the plain source still covers hidden names
		{"/srv/aba/c", true, "/srv", "aba/c"},          // too short for both ends
	} {
		root, rel, err := CheckSource(ceil, rl, ok.src, ok.ro)
		if err != nil || root != ok.root || rel != ok.rel {
			t.Errorf("checkSource(%s) = %s, %s, %v", ok.src, root, rel, err)
		}
	}
	for _, bad := range []struct {
		src string
		ro  bool
	}{
		{"/srv/b/app/x", false},    // the plain source wins, read-only
		{"/srv/a/b/app", false},    // * stands for one name
		{"/srv/a/apps", false},     // only the plain source, read-only
		{"/srv/d/app", false},      // holds the state root
		{"/srv/d/app/state", true}, // the state root
	} {
		if _, _, err := CheckSource(ceil, rl, bad.src, bad.ro); err == nil {
			t.Errorf("checkSource(%s, ro=%v) accepted", bad.src, bad.ro)
		}
	}
	// A * never matches a hidden name without a leading dot in the pattern
	if _, _, err := CheckSource([]Source{{Path: "/srv/*/app"}}, rule("/s"), "/srv/.h/app", true); err == nil {
		t.Error("checkSource matched a hidden name with *")
	}
	// Two sources with a * on the same root: read-only wins
	two := []Source{{Path: "/srv/*/app", RW: true}, {Path: "/srv/a/*"}}
	if _, _, err := CheckSource(two, rule("/s"), "/srv/a/app", false); err == nil {
		t.Error("checkSource granted read-write where a read-only glob matches the same root")
	}
}

// The rule of every sandbox under a ceiling of the whole host: only the runtime dir itself and what holds it, its
// .flatpak and launchers' dirs, /proc and /var/run are never granted
func TestCheckSourceRule(t *testing.T) {
	ceil, rl := []Source{{Path: "/"}}, rule("/home/u/.local/share")
	for src, want := range map[string]bool{"/proc/1/root": false, "/var/run/x": false, "/run/user/1000": false,
		"/run/user/1000/.flatpak/x": false, "/run/user/1000/agent-sandbox/x": false, "/run/user/1000/bus": true,
		"/home/u/.local/share/x": false, "/home/u/.local/share/own/x": true} {
		if _, _, err := CheckSource(ceil, rl, src, true); (err == nil) != want {
			t.Errorf("checkSource(%s): %v, want allowed %v", src, err, want)
		}
	}
}
