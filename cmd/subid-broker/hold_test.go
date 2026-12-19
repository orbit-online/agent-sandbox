package main

import (
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/attach"
)

// L13, OwnerCheck: the hold is answered only for a process whose mount namespace is owned by a user namespace whose
// parent is the sandbox's U1 (M2), asked by a process in U1
func TestAuthorizeHold(t *testing.T) {
	uid := unix.Getuid()
	tr := newTree(t, "")
	other := newTree(t, "")
	sandbox, err := sandboxUserns(tr.pids["bwrap"], pidfd(t, tr.pids["bwrap"]))
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(sandbox)
	if same, _ := sameNs(sandbox, "/proc/"+strconv.Itoa(tr.pids["m1"])+"/ns/user"); !same {
		t.Fatal("sandboxUserns isn't bwrap's child's user namespace")
	}
	ns, err := authorizeHold(sandbox, pidfd(t, tr.pids["m1"]), uid, pidfd(t, tr.pids["m2"]))
	if err != nil {
		t.Fatalf("M2, asked from U1: %v", err)
	}
	if same, _ := sameNs(int(ns.mnt.Fd()), "/proc/"+strconv.Itoa(tr.pids["m2"])+"/ns/mnt"); !same {
		t.Error("The mount namespace to attach in isn't M2")
	}
	ns.close()
	for _, tc := range []struct {
		name           string
		client, target int
		uid            int
		want           string
	}{
		{"a process in U2 in M1's mount namespace", tr.pids["m1"], tr.pids["u2"], uid, "isn't"},
		{"the app's own user and mount namespace (unshare -Urm)", tr.pids["m1"], tr.pids["m3"], uid, "isn't owned"},
		{"U1's own process", tr.pids["m1"], tr.pids["m1"], uid, "isn't"},
		{"a host process", tr.pids["m1"], os.Getpid(), uid, "isn't"},
		{"another sandbox's M2", tr.pids["m1"], other.pids["m2"], uid, "isn't owned"},
		{"asked from outside the sandbox", os.Getpid(), tr.pids["m2"], uid, "Client isn't"},
		{"asked from U2, as the app", tr.pids["m2"], tr.pids["m2"], uid, "Client isn't"},
		{"asked from another sandbox", other.pids["m1"], tr.pids["m2"], uid, "Client isn't"},
		{"other uid", tr.pids["m1"], tr.pids["m2"], uid + 1, "belongs to uid"},
	} {
		if _, err := authorizeHold(sandbox, pidfd(t, tc.client), tc.uid, pidfd(t, tc.target)); err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: err = %v, want %q", tc.name, err, tc.want)
		}
	}
}

// L13, ServeOnce: the broker answers the first hold request and refuses every one after it, for the same child or
// another, as the app could send once it runs (the socket is under /run in M2)
func TestHoldServedOnce(t *testing.T) {
	_, answers := holdAnswers(t, noMounts)
	if answers["answer0"] != "ok" {
		t.Errorf("First request: %q", answers["answer0"])
	}
	for _, k := range []string{"answer1", "answer2"} {
		if !strings.Contains(answers[k], "answered already") {
			t.Errorf("%s: %q, want a refusal", k, answers[k])
		}
	}
}

// L12: the answer is ok once the mounts are attached in M2 and its root is read-only, and an error, with the root
// left writable, when an attach fails
func TestHoldAttaches(t *testing.T) {
	dir := t.TempDir()
	mounts := &attach.List{Mounts: []attach.Mount{{Type: attach.TypeTmpfs, RW: true, Dest: dir + "/tmpfs"}}, Rule: testRule}
	tr, answers := holdAnswers(t, mounts)
	opts := mountOpts(t, tr.pids["m2"])
	if answers["answer0"] != "ok" || !strings.Contains(opts["/"], ",ro,") ||
		!strings.Contains(opts[dir+"/tmpfs"], ",rw,") {
		t.Errorf("First request: %q, / mounted %q, the tmpfs %q", answers["answer0"], opts["/"], opts[dir+"/tmpfs"])
	}
	mounts.Mounts = []attach.Mount{{Type: attach.TypeBind, Source: dir + "/missing", Dest: dir + "/m"}}
	tr, answers = holdAnswers(t, mounts)
	opts = mountOpts(t, tr.pids["m2"])
	if !strings.Contains(answers["answer0"], "missing") || strings.Contains(opts["/"], ",ro,") {
		t.Errorf("A failing attach: %q, / mounted %q", answers["answer0"], opts["/"])
	}
}

func mountOpts(t *testing.T, pid int) map[string]string {
	t.Helper()
	data, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/mountinfo")
	if err != nil {
		t.Fatal(err)
	}
	opts := map[string]string{}
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		f := strings.Fields(line)
		opts[f[4]] = "," + f[5] + ","
	}
	return opts
}

// holdAnswers serves a sandbox's tree with mounts and returns m1's answers, the tree still running
func holdAnswers(t *testing.T, mounts *attach.List) (*sandboxTree, map[string]string) {
	t.Helper()
	sock := filepath.Join(t.TempDir(), "sock")
	tr := newTree(t, sock)
	done := make(chan error, 1)
	go func() { done <- serve(sock, tr.pids["bwrap"], mounts) }()
	t.Cleanup(func() {
		tr.in.Close()
		tr.cmd.Wait()
		select {
		case err := <-done:
			if err != nil {
				t.Error(err)
			}
		case <-time.After(5 * time.Second):
			t.Error("Still serving after bwrap ended")
		}
	})
	answers := map[string]string{}
	for len(answers) < 3 {
		line, err := tr.out.ReadString('\n')
		if err != nil {
			t.Fatalf("Read the answers: %v", err)
		}
		k, v, _ := strings.Cut(strings.TrimSpace(line), " ")
		answers[k] = v
	}
	return tr, answers
}

// L13, ServeOnce: a refused request uses up the hold too
func TestHoldRefusedUsesItUp(t *testing.T) {
	a, b, err := unixPair()
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	defer b.Close()
	srv := &server{bwrap: os.Getpid(), bwrapPidfd: pidfd(t, os.Getpid())}
	self := pidfd(t, os.Getpid())
	if err := srv.hold(a, self); err == nil || strings.Contains(err.Error(), "answered already") {
		t.Fatalf("First request: %v", err)
	}
	if err := srv.hold(a, self); err == nil || !strings.Contains(err.Error(), "answered already") {
		t.Errorf("Second request: %v", err)
	}
}

func unixPair() (*net.UnixConn, *net.UnixConn, error) {
	fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_SEQPACKET|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return nil, nil, err
	}
	conns := make([]*net.UnixConn, 2)
	for i, fd := range fds {
		c, err := net.FileConn(os.NewFile(uintptr(fd), "pair"))
		if err != nil {
			return nil, nil, err
		}
		conns[i] = c.(*net.UnixConn)
	}
	return conns[0], conns[1], nil
}
