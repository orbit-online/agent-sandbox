package nofollow

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

func open(t *testing.T, path string, mk Make) (unix.Stat_t, error) {
	t.Helper()
	root, err := Root()
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(root)
	var st unix.Stat_t
	fd, err := Open(root, path, mk)
	if err == nil {
		defer unix.Close(fd)
		if err := unix.Fstat(fd, &st); err != nil {
			t.Fatal(err)
		}
	}
	return st, err
}

// L15, S11: a link before the last name fails the open, naming it; the last name is taken as it is, a link as the link
func TestOpen(t *testing.T) {
	d := t.TempDir()
	for _, err := range []error{os.Mkdir(d+"/dir", 0o755), os.WriteFile(d+"/dir/f", nil, 0o644),
		os.Symlink(d+"/dir", d+"/mid"), os.Symlink(d+"/dir/f", d+"/leaf")} {
		if err != nil {
			t.Fatal(err)
		}
	}
	for path, mode := range map[string]uint32{"/dir": unix.S_IFDIR, "/dir/f": unix.S_IFREG, "/leaf": unix.S_IFLNK} {
		if st, err := open(t, d+path, nil); err != nil || st.Mode&unix.S_IFMT != mode {
			t.Errorf("%s: mode %o, %v, want %o", path, st.Mode&unix.S_IFMT, err, mode)
		}
	}
	_, err := open(t, d+"/mid/f", nil)
	if want := d + "/mid is a link"; err == nil || !errors.Is(err, unix.ELOOP) || !strings.Contains(err.Error(), want) {
		t.Errorf("A link in the middle: %v, want %q", err, want)
	}
	for _, p := range []string{"rel", d + "/dir/../dir", d + "/dir/"} {
		if _, err := open(t, p, nil); err == nil {
			t.Errorf("%q opened", p)
		}
	}
}

// A link of procfs stands for its object wherever it is resolved: refused at the last name too
func TestOpenMagicLink(t *testing.T) {
	_, err := open(t, fmt.Sprintf("/proc/%d/root", os.Getpid()), nil)
	if err == nil || !strings.Contains(err.Error(), "a link of procfs") {
		t.Errorf("/proc/<pid>/root: %v", err)
	}
}

// Make makes each missing name, told which is the last, and the open goes on through what it made; a link it finds
// stays one
func TestOpenMakes(t *testing.T) {
	d := t.TempDir()
	if err := os.Symlink(d+"/elsewhere", d+"/link"); err != nil {
		t.Fatal(err)
	}
	var made []string
	mk := func(dir int, name string, last bool) error {
		made = append(made, fmt.Sprint(name, " ", last))
		if last {
			return unix.Mknodat(dir, name, unix.S_IFREG|0o644, 0)
		}
		return unix.Mkdirat(dir, name, 0o755)
	}
	if st, err := open(t, d+"/a/b/c", mk); err != nil || st.Mode&unix.S_IFMT != unix.S_IFREG {
		t.Errorf("Made %v: mode %o, %v", made, st.Mode&unix.S_IFMT, err)
	}
	if fmt.Sprint(made) != "[a false b false c true]" {
		t.Errorf("Made %v", made)
	}
	if _, err := open(t, d+"/link/x", mk); err == nil {
		t.Error("Opened through a link")
	}
	if _, err := os.Lstat(filepath.Join(d, "elsewhere")); err == nil {
		t.Error("Made a name through a link")
	}
}

// L17: the user's own directory alone, whatever its mode; a link to one, a file and another user's directory are refused
func TestOwnDir(t *testing.T) {
	d := t.TempDir()
	for _, err := range []error{os.Mkdir(d+"/dir", 0o777), os.Chmod(d+"/dir", 0o777), os.WriteFile(d+"/f", nil, 0o600),
		os.Symlink(d+"/dir", d+"/link")} {
		if err != nil {
			t.Fatal(err)
		}
	}
	root, err := Root()
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(root)
	uid := os.Getuid()
	for _, c := range []struct {
		name string
		uid  int
		want string
	}{
		{"dir", uid, ""},
		{"dir", uid + 1, fmt.Sprintf("a directory of uid %d, not of uid %d", uid, uid+1)},
		{"link", uid, "a link, not a directory"},
		{"f", uid, "a regular file, not a directory"},
	} {
		fd, err := Open(root, d+"/"+c.name, nil)
		if err != nil {
			t.Fatal(err)
		}
		err = OwnDir(fd, c.uid)
		unix.Close(fd)
		if c.want == "" && err != nil || c.want != "" && (err == nil || err.Error() != c.want) {
			t.Errorf("%s as uid %d: %v, want %q", c.name, c.uid, err, c.want)
		}
	}
}
