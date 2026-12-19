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

// L17: an existing last name is taken as it is when it is a directory of the user, whatever its mode; a file, a link
// to a directory and a dangling link refuse the start, naming the source and what is there
func TestBindsCreateExists(t *testing.T) {
	d := t.TempDir()
	if err := os.Mkdir(d+"/dir", 0o700); err != nil || os.Chmod(d+"/dir", 0o755) != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(d+"/file", []byte("f"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(d+"/dir", d+"/link"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(d+"/gone", d+"/dangling"); err != nil {
		t.Fatal(err)
	}
	if err := prepareBinds([]bindSource{{Src: d + "/dir", Missing: attach.MissingCreate}}); err != nil {
		t.Fatal(err)
	}
	if fi, err := os.Lstat(d + "/dir"); err != nil || fi.Mode() != os.ModeDir|0o755 {
		t.Errorf("dir: %v %v, want it left as it was", fi, err)
	}
	for n, what := range map[string]string{"file": "a regular file", "link": "a link", "dangling": "a link"} {
		err := prepareBinds([]bindSource{{Src: d + "/" + n, Missing: attach.MissingCreate}})
		if want := d + "/" + n + " is " + what + ", not a directory"; err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: %v, want %q", n, err, want)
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
