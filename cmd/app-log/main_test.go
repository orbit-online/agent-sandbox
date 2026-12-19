package main

import (
	"bytes"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

const header = "box\n\n6\n1\n0\n0\n0\n"

func listen(t *testing.T, path string) *net.UnixListener {
	t.Helper()
	l, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	l.SetDeadline(time.Now().Add(10 * time.Second))
	return l
}

func accept(t *testing.T, l *net.UnixListener) net.Conn {
	t.Helper()
	c, err := l.Accept()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	c.SetDeadline(time.Now().Add(10 * time.Second))
	return c
}

func started(path string) *stream {
	j := newStream(path, "box")
	go j.run()
	return j
}

// What the app prints before the journald of the sandbox listens waits for it
func TestEarlyOutputKept(t *testing.T) {
	sock := filepath.Join(t.TempDir(), "stdout")
	j := started(sock)
	io.WriteString(j, "early\n")
	time.Sleep(3 * dialRetry)
	l := listen(t, sock)
	io.WriteString(j, "late\n")
	c := accept(t, l)
	j.end(5 * time.Second)
	got, err := io.ReadAll(c)
	if want := header + "early\nlate\n"; err != nil || string(got) != want {
		t.Errorf("%q %v, want %q", got, err, want)
	}
}

// Past bufMax the copy leaves output out, and says how much once there is room again
func TestBufferBound(t *testing.T) {
	sock := filepath.Join(t.TempDir(), "stdout")
	j := started(sock)
	line := strings.Repeat("x", 1023) + "\n"
	for range 300 {
		io.WriteString(j, line)
	}
	l := listen(t, sock)
	c := accept(t, l)
	kept := make([]byte, len(header)+bufMax)
	if _, err := io.ReadFull(c, kept); err != nil {
		t.Fatal(err)
	}
	if want := header + strings.Repeat(line, bufMax/len(line)); string(kept) != want {
		t.Fatalf("Not the first %d KiB", bufMax>>10)
	}
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		j.mu.Lock()
		idle := j.sending == 0
		j.mu.Unlock()
		if idle {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("The buffer didn't drain")
		}
	}
	io.WriteString(j, "after\n")
	j.end(5 * time.Second)
	got, err := io.ReadAll(c)
	if want := "<4>app-log: 45056 bytes of output left out here: more than 256 KiB waited for the journal\nafter\n"; err != nil ||
		string(got) != want {
		t.Errorf("%q %v, want %q", got, err, want)
	}
}

type counter struct {
	mu sync.Mutex
	n  int
}

func (c *counter) Write(p []byte) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.n += len(p)
	return len(p), nil
}

func pipe(t *testing.T) (r int, w *os.File) {
	t.Helper()
	var fds [2]int
	if err := unix.Pipe2(fds[:], unix.O_CLOEXEC); err != nil {
		t.Fatal(err)
	}
	return fds[0], os.NewFile(uintptr(fds[1]), "w")
}

// The idle process stands in for an app that keeps running
func idle(t *testing.T) int {
	t.Helper()
	cmd := exec.Command("sleep", "infinity")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { cmd.Process.Kill(); cmd.Wait() })
	return cmd.Process.Pid
}

// A journald that takes nothing holds up neither the launcher nor the app
func TestJournalStalled(t *testing.T) {
	sock := filepath.Join(t.TempDir(), "stdout")
	l := listen(t, sock)
	hold := make(chan struct{})
	defer close(hold)
	go func() {
		if c, err := l.Accept(); err == nil {
			<-hold
			c.Close()
		}
	}()
	r, w := pipe(t)
	out := &counter{}
	done := make(chan error)
	go func() { done <- run(r, out, idle(t), newStream(sock, "box")) }()
	const total = 4 << 20
	written := make(chan error)
	go func() {
		_, err := w.Write(bytes.Repeat([]byte("y\n"), total/2))
		w.Close()
		written <- err
	}()
	select {
	case err := <-written:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("The app stalled")
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if out.n != total {
		t.Errorf("%d bytes passed on, want %d", out.n, total)
	}
}

// Once the app has exited, what it left in the pipe goes on, though a process it started still holds the pipe
func TestDrainAfterExit(t *testing.T) {
	r, w := pipe(t)
	defer w.Close()
	cmd := exec.Command("sleep", "0.2")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer cmd.Wait()
	j := newStream(filepath.Join(t.TempDir(), "stdout"), "box")
	j.stop()
	var out bytes.Buffer
	done := make(chan error)
	go func() { done <- run(r, &out, cmd.Process.Pid, j) }()
	io.WriteString(w, "last\n")
	select {
	case err := <-done:
		if err != nil || out.String() != "last\n" {
			t.Errorf("%q %v", out.String(), err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("Still reading after the app exited")
	}
}
