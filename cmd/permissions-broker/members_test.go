package main

import (
	"bufio"
	"fmt"
	"os"
	"os/exec"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mounts"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/wire"
)

// As the launcher re-enters with --shell: no descendant of the sandbox pid
func reenter(t *testing.T, sb *sandbox, mnt bool, env []string, script string) int {
	t.Helper()
	args := []string{fmt.Sprintf("--user=/proc/%d/ns/user", sb.pid), "--preserve-credentials"}
	if mnt {
		args = append(args, fmt.Sprintf("--mount=/proc/%d/ns/mnt", sb.pid))
	}
	cmd := exec.Command("nsenter", append(args, "sh", "-c", script)...)
	cmd.Env = env
	out, _ := cmd.StdoutPipe()
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { cmd.Process.Kill(); cmd.Wait() })
	line, err := bufio.NewReader(out).ReadString('\n')
	pid, perr := strconv.Atoi(strings.TrimSpace(line))
	if err != nil || perr != nil {
		t.Fatalf("Re-entry: %q, %v", line, err)
	}
	return pid
}

// P5
func TestHoldersReentry(t *testing.T) {
	src := t.TempDir()
	b, _, _ := sandboxC(t, "allow")
	c := folders(t, `{"path": "`+src+`"}`)
	b.caps[c.id()] = c
	g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+src+`"}`, "PT1H"))
	if err != nil {
		t.Fatal(err)
	}
	pid := reenter(t, b.sb, true, os.Environ(), "cd "+g.Path+" && echo $$ && exec sleep 60")
	holders, err := b.revoke(g.ID)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.ContainsFunc(holders, func(h mounts.Holder) bool { return h.Pid == pid }) {
		t.Fatalf("The re-entry %d isn't among the holders %+v", pid, holders)
	}
	if err := b.endHeld(g.ID); err != nil {
		t.Fatal(err)
	}
	for range 50 {
		if _, err := os.Stat(fmt.Sprintf("/proc/%d/cwd", pid)); err != nil {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Error("The re-entry wasn't ended")
}

// L9: once the bwrap of the FHS env copied M1, a share would reach nothing
func TestShareTooLate(t *testing.T) {
	b, _ := testBroker(t)
	standIn(t, b)
	reenter(t, b.sb, true, os.Environ(), "exec unshare --user --mount --map-current-user sh -c 'echo $$; exec sleep 60'")
	if err := b.shareFrom(peerAt(t, b.sb.pid)); err == nil {
		t.Error("Shared after the sandbox's mount namespace was copied")
	}
}

// Host helpers in the user namespace of the sandbox hold no copy of M1: ip of the network setup runs on the host
// mounts, the clone helper in a mount namespace made from them
func TestShareHostHelpers(t *testing.T) {
	b, _ := testBroker(t)
	standIn(t, b)
	for _, script := range []string{"exec sleep 60", "exec unshare --mount sleep 60"} {
		cmd := exec.Command("nsenter", fmt.Sprintf("--user=/proc/%d/ns/user", b.sb.pid),
			fmt.Sprintf("--uts=/proc/%d/ns/uts", b.sb.pid), "--preserve-credentials", "--keep-caps", "sh", "-c", script)
		if err := cmd.Start(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { cmd.Process.Kill(); cmd.Wait() })
		// nsenter and sh exec in place, so sleep runs once the namespaces are joined and the mount one made
		waitUntil(t, "the helper to run", func() bool {
			comm, _ := os.ReadFile(fmt.Sprintf("/proc/%d/comm", cmd.Process.Pid))
			return string(comm) == "sleep\n"
		})
	}
	if err := b.shareFrom(peerAt(t, b.sb.pid)); err != nil {
		t.Fatal(err)
	}
}

// P5
func TestHoldersOnRelease(t *testing.T) {
	src := t.TempDir()
	b, hold, out := sandboxC(t, "allow")
	c := folders(t, `{"path": "`+src+`"}`)
	b.caps[c.id()] = c
	g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "`+src+`"}`, "PT1H"))
	if err != nil {
		t.Fatal(err)
	}
	fmt.Fprintf(hold, "hold %s\n", g.Path)
	var pid int
	if _, err := fmt.Fscan(out, &pid); err != nil || pid <= 0 {
		t.Fatal(pid, err)
	}
	if err := b.release(g.ID, "released from inside"); err != nil {
		t.Fatal(err)
	}
	res := b.handleControl(nil, peerAt(t, os.Getpid()), wire.Request{Op: "state"})
	if len(res.Held) != 1 || res.Held[0].Grant != g.ID || len(res.Held[0].Holders) != 1 || res.Held[0].Holders[0].Pid != pid {
		t.Fatalf("Held after a release: %+v", res.Held)
	}
	// Another start time stands for a process that reused the pid
	stale := res.Held[0].Holders[0]
	stale.Start++
	if err := b.endHolders([]mounts.Holder{stale}); err != nil {
		t.Error(err)
	}
	time.Sleep(300 * time.Millisecond)
	if _, ok := mounts.StartTime(pid); !ok {
		t.Error("Ended a process by a stale record")
	}
	if res := b.handleControl(nil, peerAt(t, os.Getpid()), wire.Request{Op: "end", Grants: []string{g.ID}}); res.Error != "" {
		t.Error(res.Error)
	}
	for range 50 {
		if _, ok := mounts.StartTime(pid); !ok {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Error("The holder wasn't ended")
}
