package mounts

import (
	"os"
	"path/filepath"
	"testing"
)

func TestCheckDenied(t *testing.T) {
	for _, bad := range []string{"", "relative", "./x"} {
		if _, err := CheckDenied([]string{bad}); err == nil {
			t.Errorf("checkDenied accepted %q", bad)
		}
	}
	dir := t.TempDir()
	if err := os.Symlink(dir, filepath.Join(dir, "link")); err != nil {
		t.Fatal(err)
	}
	if got, err := CheckDenied([]string{filepath.Join(dir, "link")}); err != nil || got[0] != dir {
		t.Errorf("checkDenied = %v, %v; want the link resolved", got, err)
	}
}

func TestCheckSource(t *testing.T) {
	ceil := []Source{{Path: "/srv/notes"}, {Path: "/srv/work", RW: true}, {Path: "/srv/work/keep-ro"}, {Path: "/dev/kvm"}}
	denied := []string{"/srv/work/state"}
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
	} {
		root, rel, err := CheckSource(ceil, denied, ok.src, ok.ro)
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
		{"/srv/work/state/x", true}, // denied
		{"/srv/work", true},         // holds a denied directory
		{"/srv", true},
		{"/srv/work/keep-ro/x", false}, // the longest source decides, and it's read-only
	} {
		if _, _, err := CheckSource(ceil, denied, bad.src, bad.ro); err == nil {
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
	denied := []string{"/srv/d/app/state"}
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
		{"/srv/d/app/x", false, "/srv/d/app", "x"},     // beside the denied directory
		{"/srv/.h/apps", true, "/srv", ".h/apps"},      // the plain source still covers hidden names
		{"/srv/aba/c", true, "/srv", "aba/c"},          // too short for both ends
	} {
		root, rel, err := CheckSource(ceil, denied, ok.src, ok.ro)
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
		{"/srv/d/app", false},      // holds a denied directory
		{"/srv/d/app/state", true}, // denied
	} {
		if _, _, err := CheckSource(ceil, denied, bad.src, bad.ro); err == nil {
			t.Errorf("checkSource(%s, ro=%v) accepted", bad.src, bad.ro)
		}
	}
	// A * never matches a hidden name without a leading dot in the pattern
	if _, _, err := CheckSource([]Source{{Path: "/srv/*/app"}}, nil, "/srv/.h/app", true); err == nil {
		t.Error("checkSource matched a hidden name with *")
	}
	// Two sources with a * on the same root: read-only wins
	two := []Source{{Path: "/srv/*/app", RW: true}, {Path: "/srv/a/*"}}
	if _, _, err := CheckSource(two, nil, "/srv/a/app", false); err == nil {
		t.Error("checkSource granted read-write where a read-only glob matches the same root")
	}
}
