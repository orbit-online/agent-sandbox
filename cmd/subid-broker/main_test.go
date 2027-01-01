package main

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/attach"
	"github.com/orbit-online/agent-sandbox/internal/denied"
	"github.com/orbit-online/agent-sandbox/internal/proc"
)

var (
	testRule = denied.Rule{StateRoot: "/nonexistent/state", StateDir: "/nonexistent/state/app",
		RuntimeDir: "agent-sandbox"}
	noMounts = &attach.List{Rule: testRule}
)

// Re-executed as the processes authorize and authorizeHold inspect. wait: blocks until stdin closes. nest: also starts a wait child
// in a user namespace of its own and prints its pid
func TestMain(m *testing.M) {
	if len(os.Args) == 2 && os.Args[1] == "attach" {
		if err := attach.Helper(os.Stdin); err != nil {
			os.Stderr.WriteString(err.Error() + "\n")
			os.Exit(1)
		}
		os.Exit(0)
	}
	switch os.Getenv("SUBID_BROKER_TEST") {
	case "wait":
		io.Copy(io.Discard, os.Stdin)
		os.Exit(0)
	case "bwrap", "m1", "m2":
		tree(os.Getenv("SUBID_BROKER_TEST"))
		os.Exit(0)
	case "nest":
		child, _, err := start()
		if err != nil {
			os.Stderr.WriteString("Start a userns in the client's: " + err.Error() + "\n")
			os.Exit(1)
		}
		os.Stdout.WriteString(strconv.Itoa(child.Process.Pid) + "\n")
		io.Copy(io.Discard, os.Stdin)
		os.Exit(0)
	}
	os.Exit(m.Run())
}

// In a user namespace of its own, the caller's uid and gid mapped to 0: a process can only create one below
// that while its gid is mapped too
func ownUserns() *syscall.SysProcAttr {
	return &syscall.SysProcAttr{
		Cloneflags:  syscall.CLONE_NEWUSER,
		UidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: os.Getuid(), Size: 1}},
		GidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: os.Getgid(), Size: 1}},
	}
}

// Close the returned stdin to end the process
func start() (*exec.Cmd, io.WriteCloser, error) {
	cmd := exec.Command("/proc/self/exe")
	cmd.Env = append(os.Environ(), "SUBID_BROKER_TEST=wait")
	cmd.SysProcAttr = ownUserns()
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, nil, err
	}
	return cmd, stdin, cmd.Start()
}

func pidfd(t *testing.T, pid int) int {
	t.Helper()
	fd, err := unix.PidfdOpen(pid, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { unix.Close(fd) })
	return fd
}

func TestParseMap(t *testing.T) {
	pid, m, err := parseMap(strings.Fields("42 0 1000 1 1 0 1000 1001 1001 64535"))
	if err != nil || pid != 42 || m != "0 1000 1\n1 0 1000\n1001 1001 64535\n" {
		t.Errorf("parseMap = %d %q %v", pid, m, err)
	}
	for _, args := range []string{"", "42", "42 0 1000", "42 0 1000 1 1", "x 0 1000 1", "42 0 -1 1", "42 0 1000 4294967296", "42 0 1000 1\n"} {
		if _, _, err := parseMap(strings.Fields(args)); err == nil && args != "42 0 1000 1\n" {
			t.Errorf("parseMap(%q) accepted", args)
		}
	}
}

func TestAuthorize(t *testing.T) {
	uid := unix.Getuid()

	// A client in a userns of its own (as the sandbox), and the target it starts in a userns below that
	client := exec.Command("/proc/self/exe")
	client.Env = append(os.Environ(), "SUBID_BROKER_TEST=nest")
	client.SysProcAttr = ownUserns()
	client.Stderr = os.Stderr
	clientIn, err := client.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	clientOut, err := client.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := client.Start(); err != nil {
		t.Fatalf("Start client in a new userns: %v", err)
	}
	defer func() { clientIn.Close(); client.Wait() }()
	line, err := bufio.NewReader(clientOut).ReadString('\n')
	if err != nil {
		t.Fatalf("Read target's pid: %v", err)
	}
	target, err := strconv.Atoi(strings.TrimSpace(line))
	if err != nil {
		t.Fatal(err)
	}
	// Beside the client's userns, not below it
	sibling, siblingIn, err := start()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { siblingIn.Close(); sibling.Wait() }()

	parent, dir, pid, err := authorize(pidfd(t, client.Process.Pid), uid, pidfd(t, target))
	if err != nil {
		t.Fatalf("Target below the client: %v", err)
	}
	if pid != target {
		t.Errorf("pid = %d, want %d", pid, target)
	}
	if same, _ := sameNs(int(parent.Fd()), "/proc/"+strconv.Itoa(client.Process.Pid)+"/ns/user"); !same {
		t.Error("Parent isn't the client's userns")
	}
	parent.Close()
	dir.Close()

	for _, tc := range []struct {
		name           string
		client, target int
		uid            int
		want           string
	}{
		{"client outside a sandbox", os.Getpid(), sibling.Process.Pid, uid, "Client isn't in a sandbox"},
		{"sibling userns", client.Process.Pid, sibling.Process.Pid, uid, "isn't below the client's"},
		{"client's own userns", client.Process.Pid, client.Process.Pid, uid, "isn't below the client's"},
		{"other uid", client.Process.Pid, target, uid + 1, "belongs to uid"},
	} {
		if _, _, _, err := authorize(pidfd(t, tc.client), tc.uid, pidfd(t, tc.target)); err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: err = %v, want %q", tc.name, err, tc.want)
		}
	}
}

func TestServeEndsWithPid(t *testing.T) {
	sock := filepath.Join(t.TempDir(), "sock")
	if err := serve(sock, 1<<22, noMounts); err == nil || !strings.Contains(err.Error(), "Opening pidfd") {
		t.Errorf("Gone pid: %v", err)
	}
	cmd, stdin, err := start()
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan error)
	go func() { done <- serve(sock, cmd.Process.Pid, noMounts) }()
	for i := 0; ; i++ {
		if _, err := os.Stat(sock); err == nil {
			break
		}
		if i == 100 {
			t.Fatal("No socket")
		}
		time.Sleep(10 * time.Millisecond)
	}
	select {
	case err := <-done:
		t.Fatalf("Ended while the process runs: %v", err)
	case <-time.After(100 * time.Millisecond):
	}
	stdin.Close()
	cmd.Wait()
	select {
	case err := <-done:
		if err != nil {
			t.Error(err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("Still serving after the process ended")
	}
	if _, err := os.Stat(sock); err == nil {
		t.Error("Socket left behind")
	}
}

// A sandbox's processes, as the hold sees them (README.md, Namespaces): bwrap on the host; its child m1 in U1, init of
// a pid namespace and in uts and network namespaces of its own; m2 in U2 below it, with a mount namespace of its own, as the FHS env's bwrap child; u2
// in U2 beside it in M1's mount namespace (m1's own, with its /proc); m3 in a user and mount namespace of m2's own, as the app's unshare -Urm.
// Each prints its name and waits for stdin to close. With HOLD_SOCKET, m1 asks the broker there for m2's hold twice,
// and once for its own, and prints the answers
func tree(role string) {
	spawn := func(name string, flags uintptr) int {
		mode := name
		if name == "u2" || name == "m3" {
			mode = "wait"
		}
		cmd := exec.Command("/proc/self/exe")
		cmd.Env = append(os.Environ(), "SUBID_BROKER_TEST="+mode, "SUBID_BROKER_NAME="+name)
		cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
		cmd.SysProcAttr = ownUserns()
		cmd.SysProcAttr.Cloneflags |= flags
		if err := cmd.Start(); err != nil {
			os.Stderr.WriteString("Start " + name + ": " + err.Error() + "\n")
			os.Exit(1)
		}
		os.Stdout.WriteString(name + "\n")
		return cmd.Process.Pid
	}
	switch role {
	case "bwrap":
		spawn("m1", syscall.CLONE_NEWPID|syscall.CLONE_NEWNS|syscall.CLONE_NEWUTS|syscall.CLONE_NEWNET)
	case "m1":
		// A /proc of its pid namespace, where Go writes its children's maps, as bwrap's --proc
		err := unix.Mount("", "/", "", unix.MS_PRIVATE|unix.MS_REC, "")
		if err == nil {
			err = unix.Mount("proc", "/proc", "proc", 0, "")
		}
		if err != nil {
			os.Stderr.WriteString("Mount m1's /proc: " + err.Error() + "\n")
			os.Exit(1)
		}
		m2 := spawn("m2", syscall.CLONE_NEWNS)
		spawn("u2", 0)
		if os.Getenv("HOLD_SOCKET") != "" {
			holdRequests(m2)
		}
	case "m2":
		spawn("m3", syscall.CLONE_NEWNS)
	}
	io.Copy(io.Discard, os.Stdin)
}

// m1's requests, by pids of its own pid namespace, as the launcher's helper asks
func holdRequests(m2 int) {
	os.Setenv("SUBID_BROKER_SOCKET", os.Getenv("HOLD_SOCKET"))
	for i, pid := range []int{m2, m2, os.Getpid()} {
		answer := "ok"
		err := request("hold\n", pid)
		// The socket exists between bind and listen. Retry only a failed first dial, never a sent hold.
		for deadline := time.Now().Add(5 * time.Second); i == 0 && err != nil && time.Now().Before(deadline); {
			var op *net.OpError
			if !errors.As(err, &op) || op.Op != "dial" || !(errors.Is(err, unix.ENOENT) || errors.Is(err, unix.ECONNREFUSED)) {
				break
			}
			time.Sleep(10 * time.Millisecond)
			err = request("hold\n", pid)
		}
		if err != nil {
			answer = err.Error()
		}
		os.Stdout.WriteString("answer" + strconv.Itoa(i) + " " + answer + "\n")
	}
}

type sandboxTree struct {
	cmd  *exec.Cmd
	in   io.WriteCloser
	pids map[string]int
	out  *bufio.Reader
}

// newTree starts a sandbox's processes (tree), and with socket m1's requests to the broker there. Their pids on the
// host come from the process tree, by the name each has in its environment
func newTree(t *testing.T, socket string) *sandboxTree {
	t.Helper()
	cmd := exec.Command("/proc/self/exe")
	cmd.Env = append(os.Environ(), "SUBID_BROKER_TEST=bwrap", "HOLD_SOCKET="+socket)
	cmd.Stderr = os.Stderr
	in, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	tr := &sandboxTree{cmd: cmd, in: in, pids: map[string]int{"bwrap": cmd.Process.Pid}, out: bufio.NewReader(out)}
	t.Cleanup(func() { in.Close(); cmd.Wait() })
	for range 4 {
		if _, err := tr.out.ReadString('\n'); err != nil {
			t.Fatalf("Read the tree's names: %v", err)
		}
	}
	var walk func(pid int)
	walk = func(pid int) {
		children, _ := proc.Children(pid)
		for _, f := range children {
			child, _ := strconv.Atoi(f)
			env, _ := os.ReadFile(fmt.Sprintf("/proc/%d/environ", child))
			for _, v := range strings.Split(string(env), "\x00") {
				if name, ok := strings.CutPrefix(v, "SUBID_BROKER_NAME="); ok {
					tr.pids[name] = child
				}
			}
			walk(child)
		}
	}
	walk(cmd.Process.Pid)
	if len(tr.pids) != 5 {
		t.Fatalf("The tree's pids: %v", tr.pids)
	}
	return tr
}
