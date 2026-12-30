package main

import (
	"slices"
	"strings"

	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/rules"
)

const errNoReply = "org.freedesktop.DBus.Error.NoReply"

func (m *model) fromPeer(t *refClient, sender string, broadcast, call bool, serial uint32, path, iface, member string) bool {
	if t == nil || t.closed || !t.helloed {
		return false
	}
	if broadcast {
		_, fs := m.lookup(t, sender)
		if !rules.BroadcastPasses(fs, path, iface, member) {
			return false
		}
	}
	t.raise(sender, rules.See)
	if call {
		t.peer[peerKey{sender, serial}] = true
	}
	return true
}

func (m *model) replyTo(t *refClient, sender string, rs uint32) (refCall, bool) {
	if t == nil || t.closed || !t.helloed {
		return refCall{}, false
	}
	call, ok := t.pending[rs]
	if !ok || call.to == "bus" && sender != "bus" {
		return refCall{}, false
	}
	delete(t.pending, rs)
	return call, true
}

func (m *model) nameOwnerChanged(name, old, new string) {
	for _, c := range m.registered() {
		if !m.watches(name) {
			continue
		}
		if p, _ := m.lookup(c, name); p < rules.See {
			continue
		}
		c.addOwned(new, name)
		m.rec(c.role, "S NameOwnerChanged bus -> * [%s %s %s]", name, old, new)
	}
}

func (m *model) acquired(name, role string) {
	m.owners[name] = role
	m.rec(role, "S NameAcquired bus -> %s [%s]", role, name)
	m.nameOwnerChanged(name, "", role)
	if name != lazyName {
		return
	}
	for _, k := range m.lazy {
		if call, ok := m.replyTo(m.clients[k.caller], "bus", k.serial); ok {
			m.rec(k.caller, "R %s bus [1]", call.tok)
		}
	}
	m.lazy = nil
}

// A disconnect releases the name without sending NameLost to the departing owner.
func (m *model) released(name, role string, lost bool) {
	delete(m.owners, name)
	if lost {
		m.rec(role, "S NameLost bus -> %s [%s]", role, name)
	}
	m.nameOwnerChanged(name, role, "")
}

func (m *model) leave(roles ...string) {
	var gone []string
	for _, role := range roles {
		if c := m.clients[role]; c != nil {
			if c.helloed && !c.closed {
				gone = append(gone, role)
			}
			c.closed = true
		}
	}
	for _, role := range gone {
		m.left(role)
	}
}

func (m *model) left(role string) {
	for _, name := range mapsKeys(m.owners) {
		if m.owners[name] == role {
			m.released(name, role, false)
		}
	}
	for _, c := range m.registered() {
		for s, call := range c.pending {
			if call.to == role {
				delete(c.pending, s)
				m.rec(c.role, "E %s bus %s", call.tok, errNoReply)
			}
		}
	}
	for _, svc := range m.svcs {
		for s, call := range svc.out {
			if call.to == role {
				delete(svc.out, s)
				m.rec(svc.role, "E %s bus %s", call.tok, errNoReply)
			}
		}
	}
	m.lazy = slices.DeleteFunc(m.lazy, func(k peerKey) bool { return k.caller == role })
	for k := range m.busPending {
		if k.caller == role || k.callee == role {
			delete(m.busPending, k)
		}
	}
}

func (m *model) owner(name string) string {
	if strings.Contains(name, ".") {
		return m.owners[name]
	}
	if m.svcs[name] != nil {
		return name
	}
	if c := m.clients[name]; c != nil && c.helloed && !c.closed {
		return name
	}
	return ""
}
