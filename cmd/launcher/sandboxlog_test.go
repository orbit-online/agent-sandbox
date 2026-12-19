package main

import (
	"io"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func openRoot(t *testing.T, dir string) int {
	t.Helper()
	root, err := unix.Open(dir, unix.O_PATH|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { unix.Close(root) })
	return root
}

func listen(t *testing.T, path string) *net.UnixListener {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	l, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	l.SetDeadline(time.Now().Add(5 * time.Second))
	return l
}

// A line before the socket is there is dropped; one after it waits in the socket until journald accepts
func TestSandboxLogLate(t *testing.T) {
	d := t.TempDir()
	root := openRoot(t, d)
	s := &sandboxLog{dial: func() (net.Conn, error) { return dialStdout(root, "box") }}
	io.WriteString(s, "early\n")
	l := listen(t, filepath.Join(d, "run/systemd/journal/stdout"))
	io.WriteString(s, "late\n")
	c, err := l.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	s.close()
	got, err := io.ReadAll(c)
	if want := "box\n\n6\n1\n0\n0\n0\nlate\n"; err != nil || string(got) != want {
		t.Errorf("%q %v, want %q", got, err, want)
	}
}

// After journald closed the stream, the line that finds it closed is lost and the next opens another
func TestSandboxLogReconnect(t *testing.T) {
	d := t.TempDir()
	root := openRoot(t, d)
	l := listen(t, filepath.Join(d, "run/systemd/journal/stdout"))
	s := &sandboxLog{dial: func() (net.Conn, error) { return dialStdout(root, "box") }}
	io.WriteString(s, "one\n")
	c, err := l.Accept()
	if err != nil {
		t.Fatal(err)
	}
	c.Close()
	io.WriteString(s, "lost\n")
	io.WriteString(s, "two\n")
	c, err = l.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	s.close()
	got, err := io.ReadAll(c)
	if want := "box\n\n6\n1\n0\n0\n0\ntwo\n"; err != nil || string(got) != want {
		t.Errorf("%q %v, want %q", got, err, want)
	}
}

// What the sandbox plants on the way to the socket leads nowhere: the launcher resolves it on the host
func TestOpenStdoutPlanted(t *testing.T) {
	elsewhere := t.TempDir()
	listen(t, filepath.Join(elsewhere, "run/systemd/journal/stdout"))
	for name, plant := range map[string]func(d string) error{
		"link at the socket": func(d string) error {
			os.MkdirAll(filepath.Join(d, "run/systemd/journal"), 0o755)
			return os.Symlink(filepath.Join(elsewhere, "run/systemd/journal/stdout"), filepath.Join(d, "run/systemd/journal/stdout"))
		},
		"link at a directory": func(d string) error {
			os.MkdirAll(filepath.Join(d, "run"), 0o755)
			return os.Symlink(filepath.Join(elsewhere, "run/systemd"), filepath.Join(d, "run/systemd"))
		},
		"link at /run": func(d string) error {
			return os.Symlink(filepath.Join(elsewhere, "run"), filepath.Join(d, "run"))
		},
		"a file": func(d string) error {
			os.MkdirAll(filepath.Join(d, "run/systemd/journal"), 0o755)
			return os.WriteFile(filepath.Join(d, "run/systemd/journal/stdout"), nil, 0o666)
		},
	} {
		d := t.TempDir()
		if err := plant(d); err != nil {
			t.Fatal(err)
		}
		if fd, err := openStdout(openRoot(t, d)); err == nil {
			unix.Close(fd)
			t.Errorf("%s: opened", name)
		}
	}
	if fd, err := openStdout(openRoot(t, elsewhere)); err != nil {
		t.Errorf("The socket itself: %v", err)
	} else {
		unix.Close(fd)
	}
}

func TestAppLogInside(t *testing.T) {
	w, end := appLog(&config{JournalInside: true})
	defer end()
	if _, ok := w.(*sandboxLog); !ok {
		t.Errorf("The output of the app goes to %v", w)
	}
}
