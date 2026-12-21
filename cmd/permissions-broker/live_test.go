package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/wire"
	"pgregory.net/rapid"
)

// models/protocol_events.als and protocol_system.als against a daemon under systemd and its sandbox, in vm-live
func TestLiveMachine(t *testing.T) {
	if os.Getenv("LIVE_CONFIG") == "" {
		t.Skip("Runs in the VM test")
	}
	lv := newLiveEnv(t)
	rapidDefault(t, "rapid.checks", "15")
	rapidDefault(t, "rapid.steps", "100")
	// Live steps are slow: in the 30 s rapid gives it by default, a failure shrinks little
	rapidDefault(t, "rapid.shrinktime", "3m")
	rapid.Check(t, func(rt *rapid.T) {
		actions := rapid.StateMachineActions(newLiveMachine(rt, lv))
		// Repeat picks actions evenly, and most requests wait for an answer
		for _, a := range []string{"Request", "Request", "Request", "Request", "WindowAnswer", "WindowAnswer",
			"WindowAnswer", "Restart"} {
			actions[a+strconv.Itoa(len(actions))] = actions[a]
		}
		if lv.lockSess == "" {
			delete(actions, "Lock")
		}
		rt.Repeat(actions)
	})
}

const liveSettle = 15 * time.Second

const (
	liveCmd         = "test"
	liveSock        = "echo"
	liveFolder      = foldersID
	liveMaxValidity = 8 * time.Hour
)

type liveEnv struct {
	cfg           config
	launcher, bin string
	root, outside string
	lockSess      string
	sb            *sandbox
	desc          map[string]string
	caps          map[string]*oracleCap
	ceiling       *ceiling
}

func newLiveEnv(t *testing.T) *liveEnv {
	cfg, err := readConfig(os.Getenv("LIVE_CONFIG"))
	if err != nil {
		t.Fatal(err)
	}
	bin := os.Getenv("LIVE_BIN")
	lv := &liveEnv{cfg: cfg, launcher: os.Getenv("LIVE_LAUNCHER"), bin: bin, root: os.Getenv("LIVE_ROOT"),
		outside: os.Getenv("LIVE_OUTSIDE"), lockSess: os.Getenv("LIVE_LOCK_SESSION"), desc: map[string]string{}}
	if lv.sb, err = lookupSandbox(os.Getenv("XDG_RUNTIME_DIR"), cfg.AppID); err != nil {
		t.Fatal(err)
	}
	res := rawCall(cfg.ControlSocket, wire.Request{Op: "state"})
	if res.Error != "" {
		t.Fatal(res.Error)
	}
	// What the summary starts with
	for _, c := range res.Capabilities {
		lv.desc[c.ID] = c.Description
		if c.Type == "command" {
			lv.desc[c.ID] = c.Title
		}
	}
	lv.caps = oracleCaps(res.Capabilities)
	// The folders the VM test makes. /srv/mounted is left out: it has a mount beneath it, which no grant reaches across
	lv.ceiling = &ceiling{stateRoot: cfg.StateRoot, stateDir: cfg.StateDir, folders: map[string]bool{lv.root: true, lv.root + "/sub": true}}
	for _, s := range cfg.Folders {
		lv.ceiling.sources = append(lv.ceiling.sources, folderSource{path: filepath.Clean(s.Path), rw: s.RW})
	}
	for _, c := range []string{liveCmd, liveSock, liveFolder} {
		if lv.desc[c] == "" {
			t.Fatalf("No capability %s: %+v", c, res.Capabilities)
		}
	}
	return lv
}

func (lv *liveEnv) control(req wire.Request) response { return rawCall(lv.cfg.ControlSocket, req) }

func (lv *liveEnv) systemctl(args ...string) (string, error) {
	out, err := exec.Command(systemctl, append([]string{"--user"}, args...)...).CombinedOutput()
	return string(out), err
}

type liveMachine struct {
	lv    *liveEnv
	m     *model
	ev    *liveEvents
	anon  *liveProc
	procs []*liveProc
	tags  int
	// The grant each was spliced under, by key
	conns map[string]string
}

// The restart leaves no grants but the standing ones, and no gates or pending requests of the last iteration
func newLiveMachine(t *rapid.T, lv *liveEnv) *liveMachine {
	mc := &liveMachine{lv: lv, conns: map[string]string{}}
	t.Cleanup(func() {
		// Denied, so their callers end
		for _, p := range mc.pendingNow() {
			lv.control(wire.Request{Op: "answer", Pending: p.id})
		}
		for _, p := range mc.procs {
			p.kill()
		}
	})
	mc.ev = lv.watch()
	t.Cleanup(func() { close(mc.ev.stop) })
	mc.restartDaemon(t)
	mc.m = newModel(time.Now(), lv.caps, lv.ceiling, lv.cfg.Grants)
	mc.m.shared, mc.m.shareAsked, mc.m.lockOK = true, true, lv.lockSess != ""
	mc.started(t)
	mc.anonymous(t)
	return mc
}

// P12. The test capabilities have no instances, so every standing grant is made.
func (mc *liveMachine) started(t *rapid.T) {
	m := mc.m
	found := map[grantKey]string{}
	for _, g := range mc.lv.control(wire.Request{Op: "state"}).Grants {
		if g.Lease == "standing" {
			found[grantKey{g.Capability, string(g.Params)}] = g.ID
		}
	}
	if len(found) != len(m.standing) {
		mc.fatalf(t, "Standing grants at start %v, want %v", found, m.standing)
	}
	for _, k := range m.standing {
		if found[k] == "" {
			mc.fatalf(t, "Standing grant %v not granted at start: %v", k, found)
		}
		m.grant(found[k], k.cap, k.params, "standing")
	}
}

func (mc *liveMachine) pendingNow() []*refPending {
	if mc.m == nil {
		return nil
	}
	return mc.m.pending
}

func (mc *liveMachine) restartDaemon(t *rapid.T) {
	// The start limit of the unit counts restarts too: reset it, or the fourth within ten minutes would end it
	if out, err := mc.lv.systemctl("reset-failed", mc.lv.cfg.Unit); err != nil {
		t.Fatalf("Reset the start limit: %v: %s", err, out)
	}
	if out, err := mc.lv.systemctl("restart", mc.lv.cfg.Unit); err != nil {
		t.Fatalf("Restart: %v: %s", err, out)
	}
	// systemctl restart returns before the new daemon serves. Its events come once it serves, its standing grants
	// made.
	out, err := mc.lv.systemctl("show", "--property=MainPID", "--value", mc.lv.cfg.Unit)
	pid, _ := strconv.Atoi(strings.TrimSpace(out))
	if err != nil || pid == 0 {
		t.Fatalf("The daemon's pid: %v: %s", err, out)
	}
	mc.waitFor(t, "the daemon's events", func() bool {
		mc.ev.mu.Lock()
		defer mc.ev.mu.Unlock()
		return mc.ev.pid == pid
	})
}

func (mc *liveMachine) anonymous(t *rapid.T) *liveProc {
	if mc.anon == nil {
		mc.anon = mc.start(t, "anonymous", mc.lv.bin, "live-agent")
	}
	return mc.anon
}

func (mc *liveMachine) start(t *rapid.T, name, exe, mode string) *liveProc {
	sock := mc.lv.cfg.SandboxGrantDir + "/request.sock"
	p := mc.lv.startProc(t, name, exe, mode, sock)
	mc.procs = append(mc.procs, p)
	return p
}

func (mc *liveMachine) fatalf(t *rapid.T, format string, args ...any) {
	t.Helper()
	t.Fatal(hexID.ReplaceAllStringFunc(compressRuns(fmt.Sprintf(format, args...)), func(id string) string {
		if g := mc.m.grants[id]; g != nil {
			return "g" + strconv.Itoa(g.seq)
		}
		return "<id>"
	}))
}

func (mc *liveMachine) waitFor(t *rapid.T, what string, cond func() bool) {
	for deadline := time.Now().Add(liveSettle); !cond(); time.Sleep(20 * time.Millisecond) {
		if time.Now().After(deadline) {
			mc.fatalf(t, "Waited for %s", what)
		}
	}
}

func (mc *liveMachine) grantedCount() int {
	mc.ev.mu.Lock()
	defer mc.ev.mu.Unlock()
	return len(mc.ev.granted)
}

func (mc *liveMachine) grantedSince(n int) []string {
	mc.ev.mu.Lock()
	defer mc.ev.mu.Unlock()
	return slices.Clone(mc.ev.granted[n:])
}

func (mc *liveMachine) waitEnded(t *rapid.T, ids ...string) {
	for _, id := range ids {
		mc.waitFor(t, "the end of grant "+id, func() bool {
			mc.ev.mu.Lock()
			defer mc.ev.mu.Unlock()
			return mc.ev.ended[id]
		})
	}
}

func (mc *liveMachine) waitDone(t *rapid.T, p *refPending) response {
	select {
	case res := <-p.done:
		return res
	case <-time.After(liveSettle):
		mc.fatalf(t, "Request %s (%s %s) not answered", p.tag, p.cap, p.params)
		return response{}
	}
}
