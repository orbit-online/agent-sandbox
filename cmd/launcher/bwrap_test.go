package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// The launcher starts its helper from its own binary, so the test binary runs as the launcher too, with the arguments
// in LAUNCHER_TEST_MAIN
func TestMain(m *testing.M) {
	if os.Getenv("LAUNCHER_TEST_MAIN") != "" {
		if len(os.Args) < 2 || os.Args[1] != "bwrap-helper" {
			os.Args = append([]string{os.Args[0]}, strings.Fields(os.Getenv("LAUNCHER_TEST_MAIN"))...)
		}
		main()
		os.Exit(0)
	}
	os.Exit(m.Run())
}

// A bwrap of the test's: it reports a child of its own on --info-fd, waits for the user namespace's block, then
// records in dir that it got it, fds 22 and 23 and its arguments
func fakeBwrap(t *testing.T, dir string) string {
	t.Helper()
	p := filepath.Join(dir, "bwrap")
	script := `#!/bin/sh
echo "$@" >` + dir + `/args
sleep 100 20>&- 21<&- & child=$!
printf '{"child-pid": %d, "mnt-namespace": 1, "pid-namespace": 1}' "$child" >&20
exec 20>&-
read -r line <&21 && echo unblocked >` + dir + `/blocked
cat <&22 >` + dir + `/subuid
cat <&23 >` + dir + `/subgid
kill "$child"
`
	if err := os.WriteFile(p, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	return p
}

func recorder(t *testing.T, dir, name, status string) string {
	t.Helper()
	p := filepath.Join(dir, name)
	if err := os.WriteFile(p, []byte("#!/bin/sh\necho \"$@\" >>"+dir+"/"+name+".log\nexit "+status+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return p
}

func launch(t *testing.T, dir, bwrap, newuidmap, options string) error {
	t.Helper()
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(self)
	cmd.Env = append(os.Environ(), "LAUNCHER_TEST_MAIN=bwrap --mode=parent --bwrap="+bwrap+
		" --newuidmap="+newuidmap+" --newgidmap="+recorder(t, dir, "newgidmap", "0")+
		" --permissions-broker="+recorder(t, dir, "broker", "0")+options+" -- --die-with-parent -- app")
	cmd.Stderr = os.Stderr
	done := make(chan error, 1)
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		return err
	case <-time.After(20 * time.Second):
		cmd.Process.Kill()
		t.Fatal("bwrap didn't end")
	}
	return nil
}

func TestBwrapParent(t *testing.T) {
	dir := t.TempDir()
	if err := launch(t, dir, fakeBwrap(t, dir), recorder(t, dir, "newuidmap", "0"), ""); err != nil {
		t.Fatal(err)
	}
	read := func(name string) string {
		data, _ := os.ReadFile(filepath.Join(dir, name))
		return strings.TrimSpace(string(data))
	}
	if got := read("args"); got != "--unshare-user --info-fd 20 --userns-block-fd 21 --die-with-parent -- app" {
		t.Errorf("bwrap's arguments: %q", got)
	}
	uidMap, _ := os.ReadFile("/proc/self/uid_map")
	m, _ := identityMap(strings.NewReader(string(uidMap)))
	if got := read("newuidmap.log"); !strings.HasSuffix(got, " "+strings.Join(mapArgs(m), " ")) {
		t.Errorf("newuidmap got %q for the map %v", got, m)
	}
	if read("blocked") != "unblocked" || read("newgidmap.log") == "" {
		t.Error("Not unblocked after both maps")
	}
	if got, want := read("subuid"), strings.TrimSpace(subidLines(m, currentUser(t), os.Getuid())); got != want {
		t.Errorf("subuid on fd 22: %q, want %q", got, want)
	}
}

func TestBwrapMapFails(t *testing.T) {
	dir := t.TempDir()
	err := launch(t, dir, fakeBwrap(t, dir), recorder(t, dir, "newuidmap", "1"), "")
	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.ExitCode() != -1 {
		t.Errorf("bwrap ended with %v, not killed", err)
	}
	if _, err := os.Stat(filepath.Join(dir, "blocked")); err == nil {
		t.Error("Unblocked without maps")
	}
}

func currentUser(t *testing.T) string {
	t.Helper()
	out, err := exec.Command("id", "-un").Output()
	if err != nil {
		t.Fatal(err)
	}
	return strings.TrimSpace(string(out))
}

// A bwrap in M1, the outer bwrap with /nix and m1Tmp alone, gets to run its command
func TestBwrapInM1(t *testing.T) {
	bwrap, err := exec.LookPath("bwrap")
	if err == nil {
		bwrap, err = filepath.EvalSymlinks(bwrap)
	}
	if err != nil {
		t.Fatal(err)
	}
	args := append([]string{"--unshare-user", "--unshare-pid", "--proc", "/proc", "--ro-bind", "/nix", "/nix"}, m1Tmp...)
	args = append(args, "--", bwrap, "--unshare-user", "--ro-bind", "/nix", "/nix", "--", bwrap, "--version")
	if out, err := exec.Command(bwrap, args...).CombinedOutput(); err != nil {
		t.Errorf("%v: %s", err, out)
	}
}

func TestNsdelegate(t *testing.T) {
	line := "35 24 0:30 / /sys/fs/cgroup rw,nosuid,nodev,noexec,relatime shared:9 - cgroup2 cgroup2 rw,%s\n"
	if err := nsdelegate([]byte(fmt.Sprintf(line, "nsdelegate,memory_recursiveprot"))); err != nil {
		t.Errorf("Refused with nsdelegate: %v", err)
	}
	err := nsdelegate([]byte(fmt.Sprintf(line, "memory_recursiveprot")))
	if err == nil || !strings.Contains(err.Error(), "options rw,memory_recursiveprot") ||
		!strings.Contains(err.Error(), "'mount -o remount,nsdelegate,") {
		t.Errorf("Without nsdelegate: %v", err)
	}
}
