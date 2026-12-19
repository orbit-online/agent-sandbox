package main

import (
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"github.com/orbit-online/agent-sandbox/internal/attach"
)

// Every missing name a private directory, whatever the umask, and the existing parent left as it was
func TestBindsCreate(t *testing.T) {
	d := t.TempDir()
	if err := os.Mkdir(d+"/p", 0o700); err != nil || os.Chmod(d+"/p", 0o755) != nil {
		t.Fatal(err)
	}
	old := syscall.Umask(0o277)
	err := prepareBinds([]bindSource{{Src: d + "/p/a/b", Missing: attach.MissingCreate}})
	syscall.Umask(old)
	if err != nil {
		t.Fatal(err)
	}
	for dir, want := range map[string]os.FileMode{"/p": 0o755, "/p/a": 0o700, "/p/a/b": 0o700} {
		if fi, err := os.Lstat(d + dir); err != nil || !fi.IsDir() || fi.Mode().Perm() != want {
			t.Errorf("%s: %v %v, want a directory of mode %o", dir, fi, err, want)
		}
	}
}

// A link in place of a parent fails the start, naming it, with nothing made where it points or beyond it
func TestBindsCreateLink(t *testing.T) {
	d := t.TempDir()
	for _, p := range []string{"target", "p"} {
		if err := os.Mkdir(filepath.Join(d, p), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(d+"/target", d+"/p/link"); err != nil {
		t.Fatal(err)
	}
	err := prepareBinds([]bindSource{{Src: d + "/p/link/a/b", Missing: attach.MissingCreate}})
	if err == nil || !strings.Contains(err.Error(), d+"/p/link is a link") {
		t.Errorf("A link in place of a parent: %v", err)
	}
	if entries, _ := os.ReadDir(d + "/target"); len(entries) > 0 {
		t.Errorf("Made %s where the link points", entries[0].Name())
	}
}

// An existing last name is left as it is: a directory, a file, a link, a dangling one too
func TestBindsCreateExists(t *testing.T) {
	d := t.TempDir()
	if err := os.Mkdir(d+"/dir", 0o700); err != nil || os.Chmod(d+"/dir", 0o755) != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(d+"/file", []byte("f"), 0o600); err != nil || os.Chmod(d+"/file", 0o644) != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(d+"/dir", d+"/link"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(d+"/gone", d+"/dangling"); err != nil {
		t.Fatal(err)
	}
	var binds []bindSource
	for _, n := range []string{"dir", "file", "link", "dangling"} {
		binds = append(binds, bindSource{Src: d + "/" + n, Missing: attach.MissingCreate})
	}
	if err := prepareBinds(binds); err != nil {
		t.Fatal(err)
	}
	for n, want := range map[string]os.FileMode{"dir": os.ModeDir | 0o755, "file": 0o644, "link": os.ModeSymlink,
		"dangling": os.ModeSymlink} {
		fi, err := os.Lstat(d + "/" + n)
		if err != nil {
			t.Fatal(err)
		}
		got := fi.Mode()
		if want == os.ModeSymlink {
			got = got.Type()
		}
		if got != want {
			t.Errorf("%s: %v, want %v", n, got, want)
		}
	}
	if _, err := os.Lstat(d + "/gone"); err == nil {
		t.Error("Made what the dangling link points to")
	}
}

// A missing source fails the start; a dangling link at its path is a source
func TestBindsFail(t *testing.T) {
	d := t.TempDir()
	if err := os.Symlink(d+"/gone", d+"/dangling"); err != nil {
		t.Fatal(err)
	}
	if err := prepareBinds([]bindSource{{Src: d + "/dangling"}}); err != nil {
		t.Errorf("A dangling link: %v", err)
	}
	err := prepareBinds([]bindSource{{Src: d + "/missing"}})
	if err == nil || err.Error() != "Bind source "+d+"/missing is missing" {
		t.Errorf("A missing source: %v", err)
	}
}

func TestBindsSkip(t *testing.T) {
	d := t.TempDir()
	if err := prepareBinds([]bindSource{{Src: d + "/missing", Missing: attach.MissingSkip}}); err != nil {
		t.Error(err)
	}
	if _, err := os.Lstat(d + "/missing"); err == nil {
		t.Error("Made the source of a bind with missing skip")
	}
}
