package main

import (
	"encoding/json"
	"maps"
	"slices"
	"time"
)

type refGrant struct {
	id, cap, params, lease string
	vals                   map[string]any
	expires                time.Time
	// Draws go by the order grants were made: ids are random
	seq int
}

type refPending struct {
	tag, cap, params string
	vals             map[string]any
	lease            string
	isCall           bool
	asked            time.Time
	options          bool
	optionsAt        time.Time
	call             *askCall
	done             chan response
	args             json.RawMessage
	id               string
}

type refGate struct {
	asking       map[string]bool
	refused      int
	blockedUntil time.Time
}

type grantKey struct{ cap, params string }

// models/protocol_state.als and protocol_events.als
type model struct {
	caps     map[string]*oracleCap
	ceiling  *ceiling
	now      time.Time
	grants   map[string]*refGrant
	gates    map[string]*refGate
	standing []grantKey
	// A daemon restart clears this history.
	ended              map[grantKey]bool
	pending            []*refPending
	shared, shareAsked bool
	lockOK             bool
	// Instances there are, and those the other launcher holds
	listed, other map[string]bool
	// As of the daemon start or the last console grant
	listening map[string]bool
	// P1
	consented map[grantKey]bool
	made      int
	stale     []string
}

func newModel(now time.Time, caps map[string]*oracleCap, ceil *ceiling, standing []standingConfig) *model {
	m := &model{caps: caps, ceiling: ceil, now: now, grants: map[string]*refGrant{}, gates: map[string]*refGate{}, listed: map[string]bool{},
		other: map[string]bool{}, consented: map[grantKey]bool{}, ended: map[grantKey]bool{}, listening: map[string]bool{}}
	for _, s := range standing {
		m.standing = append(m.standing, grantKey{s.Capability, canonical(objectOf(s.Params))})
	}
	return m
}

func (m *model) isStanding(cap, p string) bool {
	k := grantKey{cap, p}
	return slices.Contains(m.standing, k) && !m.ended[k]
}

func (m *model) endedByUser(g *refGrant) {
	if g.lease == "standing" {
		m.ended[grantKey{g.cap, g.params}] = true
	}
}

func (m *model) gate(c string) *refGate {
	if m.gates[c] == nil {
		m.gates[c] = &refGate{asking: map[string]bool{}}
	}
	return m.gates[c]
}

func params(kv map[string]any) string { return canonical(kv) }

func decode(p string) map[string]any { return objectOf(json.RawMessage(p)) }

func (m *model) matching(cap, p string) *refGrant {
	for _, g := range m.grants {
		if g.cap == cap && g.params == p {
			return g
		}
	}
	return nil
}

func (m *model) ordered() []*refGrant {
	gs := slices.Collect(maps.Values(m.grants))
	slices.SortFunc(gs, func(a, b *refGrant) int { return a.seq - b.seq })
	return gs
}

// P13
func (m *model) lockFree(cap string, vals map[string]any) bool {
	c := m.caps[cap]
	if c == nil || !c.exclusive {
		return true
	}
	name := vals[c.instanceArg]
	for _, g := range m.grants {
		if g.cap == cap && g.vals[c.instanceArg] == name {
			return false
		}
	}
	n, _ := name.(string)
	return !m.other[n]
}

func (m *model) grant(id, cap, p, lease string) (*refGrant, bool) {
	vals := decode(p)
	if !m.lockFree(cap, vals) || lease == "lock" && !m.lockOK {
		return nil, false
	}
	if cap == capConsole {
		m.listen()
	}
	m.made++
	g := &refGrant{id: id, cap: cap, params: p, vals: vals, lease: lease, seq: m.made}
	if d, ok := oracleDuration(lease); ok {
		g.expires = m.now.Add(d)
	}
	m.grants[id] = g
	return g, true
}

func (m *model) listen() {
	clear(m.listening)
	for n := range m.listed {
		if m.isInstance(capConsole, map[string]any{"name": n}) {
			m.listening[n] = true
		}
	}
}

func (m *model) endWhere(f func(*refGrant) bool) []string {
	var ended []string
	for id, g := range m.grants {
		if f(g) {
			delete(m.grants, id)
			m.stale = append(m.stale, id)
			ended = append(ended, id)
		}
	}
	return ended
}

// P14
func (m *model) closeGate(p *refPending, allowed bool) {
	g := m.gate(p.cap)
	delete(g.asking, p.params)
	if allowed {
		g.refused = 0
		return
	}
	if g.refused++; g.refused >= maxRefusals {
		g.refused = 0
		g.blockedUntil = m.now.Add(blockFor)
	}
}

func (m *model) dropPending(p *refPending) {
	m.pending = slices.DeleteFunc(m.pending, func(q *refPending) bool { return q == p })
}

// P10
func (m *model) validity(g *refGrant) time.Duration {
	v := m.caps[g.cap].maxValidity
	if left := g.expires.Sub(m.now); !g.expires.IsZero() && (v == 0 || left < v) {
		v = left
	}
	return v
}
