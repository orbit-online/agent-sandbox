package main

import (
	"encoding/json"
	"maps"
	"slices"
	"time"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/wire"
	"pgregory.net/rapid"
)

func (mc *machine) drawGrant(t *rapid.T) string {
	var live []string
	for _, g := range mc.m.ordered() {
		live = append(live, g.id)
	}
	return drawGrantID(t, live, mc.m.stale)
}

func (mc *machine) Release(t *rapid.T) {
	id := mc.drawGrant(t)
	pr, done := mc.w.peerOfPid(mc.w.anonymous().pid)
	res := mc.b.handleRequest(nil, pr, wire.Request{Op: "release", Grant: id})
	done()
	g := mc.m.grants[id]
	if g == nil {
		if res.Refused != refNoGrant {
			mc.fatalf(t, "Released %q, which isn't granted: %+v", id, res)
		}
		return
	}
	if res.Error != "" {
		mc.fatalf(t, "Release %s: %s", id, res.Error)
	}
	mc.m.endedByUser(g)
	mc.waitEnded(t, mc.m.endWhere(func(o *refGrant) bool { return o == g })...)
}

// P9
func (mc *machine) Lock(t *rapid.T) {
	mc.b.lockEvent("the screen locked")
	mc.waitEnded(t, mc.m.endWhere(func(g *refGrant) bool { return g.lease == "lock" })...)
}

// P9: the system bus went away
func (mc *machine) LockLost(t *rapid.T) {
	mc.b.mu.Lock()
	mc.b.lockOK = false
	mc.b.mu.Unlock()
	mc.b.lockEvent("the screen lock isn't watched any more")
	mc.m.lockOK = false
	mc.waitEnded(t, mc.m.endWhere(func(g *refGrant) bool { return g.lease == "lock" })...)
}

func (mc *machine) LockWatched(t *rapid.T) {
	mc.b.mu.Lock()
	mc.b.lockOK = true
	mc.b.mu.Unlock()
	mc.m.lockOK = true
}

func (mc *machine) Advance(t *rapid.T) {
	d := rapid.SampledFrom([]time.Duration{time.Second, 59 * time.Second, wire.AskTimeout, wire.OptionsTimeout, 31 * time.Minute,
		time.Hour}).Draw(t, "by")
	mc.clk.advance(d)
	m := mc.m
	m.now = m.now.Add(d)
	mc.waitEnded(t, m.endWhere(func(g *refGrant) bool { return !g.expires.IsZero() && !g.expires.After(m.now) })...)
	for _, p := range slices.Clone(m.pending) {
		if !p.options && !p.asked.Add(wire.AskTimeout).After(m.now) || p.options && !p.optionsAt.Add(wire.OptionsTimeout).After(m.now) {
			mc.refused(t, p, mc.waitDone(t, p), refUnanswered)
		}
	}
}

func (mc *machine) Revoke(t *rapid.T) {
	id := mc.drawGrant(t)
	res := mc.b.handleControl(nil, mc.w.host, wire.Request{Op: "revoke", Grant: id})
	g := mc.m.grants[id]
	if g == nil {
		if res.Refused != refNoGrant {
			mc.fatalf(t, "Revoked %q, which isn't granted: %+v", id, res)
		}
		return
	}
	if res.Error != "" {
		mc.fatalf(t, "Revoke %s: %s", id, res.Error)
	}
	mc.m.endedByUser(g)
	mc.waitEnded(t, mc.m.endWhere(func(o *refGrant) bool { return o == g })...)
}

// P12
func (mc *machine) Restart(t *rapid.T) {
	old := mc.b
	old.closeSockets()
	for _, g := range old.liveGrants() {
		old.closeConns(g)
	}
	mc.view.die()
	m := mc.m
	m.endWhere(func(*refGrant) bool { return true })
	clear(m.gates)
	clear(m.ended)
	m.pending, m.lockOK, m.shareAsked = nil, false, m.shared
	mc.startBroker(t)
}

func (mc *machine) Share(t *rapid.T) {
	pr, done := mc.w.peerOfPid(mc.w.sb.pid)
	res := mc.b.handleRequest(nil, pr, wire.Request{Op: "share"})
	done()
	if mc.m.shareAsked {
		if res.Error == "" {
			t.Fatal("Shared twice")
		}
		return
	}
	if res.Error != "" {
		mc.fatalf(t, "Share: %s", res.Error)
	}
	mc.m.shared, mc.m.shareAsked = true, true
}

// S9
func (mc *machine) ShareFromElsewhere(t *rapid.T) {
	pr, done := mc.w.peerOfPid(mc.w.anonymous().pid)
	defer done()
	if res := mc.b.handleRequest(nil, pr, wire.Request{Op: "share"}); res.Error == "" {
		t.Fatal("Shared from another mount namespace")
	}
}

func (mc *machine) Instances(t *rapid.T) {
	var names []string
	for _, n := range mc.names {
		if rapid.Bool().Draw(t, "listed "+n) {
			names = append(names, n)
		}
	}
	mc.setListed(names)
	mc.hungUp(t, func(c *openConn) bool { return !mc.m.listed[c.name] })
}

// P13
func (mc *machine) OtherLauncher(t *rapid.T) {
	n := rapid.SampledFrom(mc.names).Draw(t, "instance")
	if mc.m.other[n] {
		mc.otherLocks[n]()
		delete(mc.otherLocks, n)
		delete(mc.m.other, n)
		return
	}
	unlock, err := mc.caps[capVM].exclusiveLock("other", json.RawMessage(params(map[string]any{"name": n})))
	free := mc.m.lockFree(capVM, map[string]any{"name": n}) && mc.m.isInstance(capVM, map[string]any{"name": n})
	if free != (err == nil) {
		mc.fatalf(t, "The other launcher took %s: %v, want it free %v", n, err, free)
	}
	if err == nil {
		mc.otherLocks[n] = unlock
		mc.m.other[n] = true
	}
}

// S6, P6
func (mc *machine) AttackControl(t *rapid.T) {
	req := wire.Request{Op: rapid.SampledFrom([]string{"answer", "revoke", "state", "end"}).Draw(t, "op"),
		Allow: true, Lease: "PT8H", Grant: mc.drawGrant(t), Grants: slices.Collect(maps.Keys(mc.m.grants))}
	if len(mc.m.pending) > 0 {
		req.Pending = mc.m.pending[0].id
	}
	pr, done := mc.w.peerOfPid(mc.w.anonymous().pid)
	defer done()
	if res := mc.b.handleControl(nil, pr, req); res.Error != "Only from the host" {
		mc.fatalf(t, "control.sock served the sandbox's %s: %+v", req.Op, res)
	}
}
