package main

import (
	"encoding/json"
	"path"
	"path/filepath"
	"slices"
	"strings"
)

type verdict struct {
	// The docs give no order among the rules, so a refusal may name any one broken
	broken []refusal
	kind   string // live, standing or ask; grant after an Allow
	grant  *refGrant
	params string
	vals   map[string]any
	lease  string
}

func (v verdict) refused() bool { return len(v.broken) > 0 }

type folderSource struct {
	path string
	rw   bool
}

// Where two sources match a root as long, which the docs leave open, one without a * decides, then a read-only one
type ceiling struct {
	sources             []folderSource
	stateRoot, stateDir string
	// The folders there are, cleaned: what a mount can reach
	folders map[string]bool
}

func beneath(p, dir string) bool {
	return p == dir || strings.HasPrefix(p, strings.TrimSuffix(dir, "/")+"/")
}

func matched(source, p string) (string, bool) {
	want := strings.Split(source, "/")
	got := strings.Split(p, "/")
	if len(got) < len(want) {
		return "", false
	}
	for i, w := range want {
		if ok, _ := path.Match(w, got[i]); !ok || strings.HasPrefix(got[i], ".") && !strings.HasPrefix(w, ".") {
			return "", false
		}
	}
	return strings.Join(got[:len(want)], "/"), true
}

func (c *ceiling) allows(p string, ro bool) (passes, mountable bool) {
	if !filepath.IsAbs(p) {
		return false, false
	}
	p = filepath.Clean(p)
	if beneath(c.stateRoot, p) || beneath(p, c.stateRoot) && !beneath(p, c.stateDir) {
		return false, false
	}
	rank := func(s folderSource, top string) []int {
		return []int{len(top), btoi(!strings.Contains(s.path, "*")), btoi(!s.rw)}
	}
	var best []int
	rw := false
	for _, s := range c.sources {
		if top, ok := matched(s.path, p); ok && (best == nil || slices.Compare(rank(s, top), best) > 0) {
			best, rw = rank(s, top), s.rw
		}
	}
	if best == nil || !ro && !rw {
		return false, false
	}
	return true, c.folders[p]
}

func btoi(b bool) int {
	if b {
		return 1
	}
	return 0
}

func folderValues(vals map[string]any) (string, bool) {
	path, _ := vals["path"].(string)
	ro, set := vals["ro"].(bool)
	return path, !set || ro
}

func (m *model) judge(call bool, id, command string, params, args json.RawMessage, reason, lease string) verdict {
	c := m.caps[id]
	if c == nil || call && c.typ != "command" || call && c.commands[command] == nil {
		return verdict{broken: []refusal{refUnknown}}
	}
	var v verdict
	if paramsOK(c.params, params) {
		v.vals = objectOf(params)
		v.params = canonical(v.vals)
	} else {
		v.broken = append(v.broken, refParams)
	}
	if call && !argumentsOK(c.commands[command], args) {
		v.broken = append(v.broken, refArguments)
	}
	if oracleReason(reason) == "" {
		v.broken = append(v.broken, refReason)
	}
	v.lease = leaseOf(lease)
	if !m.leaseOK(v.lease, call) {
		v.broken = append(v.broken, refLease)
	}
	if v.vals != nil {
		v.broken = append(v.broken, m.reach(id, v.vals)...)
	}
	if v.refused() {
		return v
	}
	if g := m.matching(id, v.params); g != nil {
		v.kind, v.grant = "live", g
		return v
	}
	if m.isStanding(id, v.params) {
		v.kind = "standing"
		return v
	}
	if g := m.gate(id); g.asking[v.params] || len(g.asking) >= maxAsking {
		v.broken = []refusal{refAsking}
	} else if m.now.Before(g.blockedUntil) {
		v.broken = []refusal{refBlocked}
	} else {
		v.kind = "ask"
	}
	return v
}

func (m *model) leaseOK(lease string, call bool) bool {
	l, ok := leaseKind(lease)
	return ok && (l != "lock" || m.lockOK) && (l != "once" || call)
}

func (m *model) reach(id string, vals map[string]any) []refusal {
	c := m.caps[id]
	var broken []refusal
	if c.typ == "attach" {
		if !m.shared {
			broken = append(broken, refUnshared)
		}
		if passes, _ := m.ceiling.allows(folderValues(vals)); !passes {
			broken = append(broken, refCeiling)
		}
	}
	if c.instanceArg != "" && !m.isInstance(id, vals) {
		broken = append(broken, refInstance)
	}
	return broken
}

// The instance of a host socket names its address, a file name of 80 bytes at most
func (m *model) isInstance(id string, vals map[string]any) bool {
	c := m.caps[id]
	name, ok := vals[c.instanceArg].(string)
	return ok && m.listed[name] && c.params[c.instanceArg].accepts(name, oracleMaxParam) &&
		(c.typ != "socket" || len(name) <= 80)
}

func (m *model) answered(p *refPending, lease string, params json.RawMessage) verdict {
	v := verdict{params: p.params, vals: p.vals, lease: lease}
	if lease == "" {
		v.lease = p.lease
	}
	if !m.leaseOK(v.lease, p.isCall) {
		v.broken = append(v.broken, refLease)
	}
	c := m.caps[p.cap]
	if len(params) > 0 {
		switch {
		case !paramsOK(c.params, params):
			v.broken = append(v.broken, refParams)
		case (c.typ == "command" || c.typ == "port") && canonical(objectOf(params)) != p.params:
			v.broken = append(v.broken, refParams)
		default:
			v.vals = objectOf(params)
			v.params = canonical(v.vals)
		}
	}
	if !slices.Contains(v.broken, refParams) {
		for _, r := range m.reach(p.cap, v.vals) {
			if r != refUnshared {
				v.broken = append(v.broken, r)
			}
		}
	}
	if v.refused() {
		return v
	}
	if g := m.matching(p.cap, v.params); g != nil {
		v.kind, v.grant = "live", g
		return v
	}
	if !m.lockFree(p.cap, v.vals) {
		v.broken = []refusal{refHeld}
		return v
	}
	if c.typ == "attach" {
		if _, mountable := m.ceiling.allows(folderValues(v.vals)); !mountable {
			v.broken = []refusal{refFailed}
			return v
		}
	}
	v.kind = "grant"
	return v
}

func leaseOf(lease string) string {
	if lease == "" {
		return defaultLease
	}
	return lease
}

func refusedAs(res response, v verdict) bool {
	return res.Error != "" && slices.Contains(v.broken, res.Refused)
}
