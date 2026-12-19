package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/hostsock"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/schema"
)

const socketsDir = "sockets"

type socketConfig struct {
	Name        string                     `json:"name"`
	Description string                     `json:"description"`
	Path        string                     `json:"path,omitempty"`
	Bounding    map[string]json.RawMessage `json:"bounding,omitempty"`
	GrantedBy   string                     `json:"grantedBy,omitempty"`
}

func loadSockets(cfgs []socketConfig, caps map[string]*capability) error {
	for _, sc := range cfgs {
		c := &capability{Name: sc.Name, Type: "socket", Description: sc.Description, Params: sc.Bounding, Path: sc.Path,
			GrantedBy: sc.GrantedBy}
		if err := c.check(); err != nil {
			return fmt.Errorf("Host socket %s: %w", sc.Name, err)
		}
		if err := c.resolveGrantor(caps); err != nil {
			return fmt.Errorf("Host socket %s: %w", sc.Name, err)
		}
		if _, dup := caps[c.id()]; dup {
			return fmt.Errorf("Capability %s declared twice", c.id())
		}
		caps[c.id()] = c
	}
	return nil
}

func (c *capability) checkSocket() error {
	if !commandName.MatchString(c.Name) {
		return fmt.Errorf("name %q: letters, digits and -", c.Name)
	}
	if c.Description == "" {
		return errors.New("no description: the consent names it")
	}
	if err := c.checkBounding(); err != nil {
		return err
	}
	if c.glob == "" && (c.Path == "" || len(c.schemas) > 0) || c.glob != "" && (c.Path != "" || len(c.schemas) != 1) {
		return errors.New("a path, or no path and one bounding argument with instances")
	}
	for _, p := range []string{c.Path, c.glob} {
		if v := hostsock.UnsetVariable(p); v != "" {
			return fmt.Errorf("%s: $%s isn't set", p, v)
		}
	}
	if len(c.Name) > hostsock.MaxAddrName {
		return fmt.Errorf("name %q: %d characters at most, the length an address may have", c.Name, hostsock.MaxAddrName)
	}
	if c.Path != "" {
		return hostsock.Refused(expandPath(c.Path))
	}
	if s := c.schemas[c.globArg]; s.MaxLength == nil || *s.MaxLength > hostsock.MaxAddrName {
		n := hostsock.MaxAddrName
		if s.MaxLength != nil && *s.MaxLength < n {
			n = *s.MaxLength
		}
		s.MaxLength = &n
	}
	return hostsock.RefusedGlob(expandPath(c.glob))
}

func (c *capability) resolveGrantor(caps map[string]*capability) error {
	if c.GrantedBy == "" {
		return nil
	}
	g, ok := caps[c.GrantedBy]
	if !ok || g.Type != "command" {
		return fmt.Errorf("grantedBy %s: no host command capability of that name", c.GrantedBy)
	}
	same := len(g.Params) == len(c.Params)
	for k := range c.Params {
		if _, ok := g.Params[k]; !ok {
			same = false
		}
	}
	if !same {
		return fmt.Errorf("grantedBy %s: its bounding arguments %s aren't the socket's %s", c.GrantedBy,
			paramNames(g.Params), paramNames(c.Params))
	}
	c.grantor = g
	return nil
}

func paramNames(params map[string]json.RawMessage) string {
	names := make([]string, 0, len(params))
	for k := range params {
		names = append(names, k)
	}
	sort.Strings(names)
	return "[" + strings.Join(names, " ") + "]"
}

// ridingAddr is the address of c, which a grant of its grantor opens, for the parameters of that grant. Synced first:
// the instance may have just appeared
func (b *broker) ridingAddr(c *capability, params json.RawMessage) string {
	b.syncSockets(c)
	addr := socketAddr(c, params)
	if !b.listening(addr) {
		return ""
	}
	return filepath.Join(b.cfg.SandboxGrantDir, addr)
}

// Test hooks
var (
	globbed    = func() {}
	beforeDial = func() {}
)

type hostListener struct {
	ln   *net.UnixListener
	host string
}

func socketAddr(c *capability, params json.RawMessage) string {
	if c.globArg == "" {
		return filepath.Join(socketsDir, c.Name)
	}
	m, _ := schema.DecodeObject(params)
	v, _ := m[c.globArg].(string)
	return filepath.Join(socketsDir, c.Name, v)
}

func (b *broker) syncSockets(c *capability) {
	// The whole sync under socketsMu: one that looked for instances before that of a grant mustn't close the
	// listener the grant opened
	b.socketsMu.Lock()
	defer b.socketsMu.Unlock()
	want := map[string]string{}
	if c.glob == "" {
		want[socketAddr(c, nil)] = expandPath(c.Path)
	} else {
		found, err := c.globMatches()
		globbed()
		if err != nil {
			slog.Warn("Host socket instances", "capability", c.id(), "err", err)
		}
		for v, host := range found {
			params, _ := json.Marshal(map[string]string{c.globArg: v})
			want[socketAddr(c, params)] = host
		}
	}
	if b.listeners == nil {
		b.listeners = map[string]*hostListener{}
	}
	mine := func(addr string) bool {
		return addr == socketAddr(c, nil) || strings.HasPrefix(addr, socketAddr(c, nil)+"/")
	}
	for addr, l := range b.listeners {
		if mine(addr) && want[addr] != l.host {
			l.ln.Close()
			_ = os.Remove(filepath.Join(b.cfg.GrantDir, addr))
			delete(b.listeners, addr)
		}
	}
	for addr, host := range want {
		if b.listeners[addr] != nil {
			continue
		}
		ln, err := hostsock.Listen(b.cfg.GrantDir, addr)
		if err != nil {
			slog.Warn("Listen for a host socket", "capability", c.id(), "at", addr, "err", err)
			continue
		}
		b.listeners[addr] = &hostListener{ln: ln, host: host}
		params := json.RawMessage(`{}`)
		if c.globArg != "" {
			params, _ = json.Marshal(map[string]string{c.globArg: filepath.Base(addr)})
		}
		go acceptLoop(ln, func(conn *net.UnixConn) { b.splice(conn, c, params, host) })
	}
}

func (b *broker) listening(addr string) bool {
	b.socketsMu.Lock()
	defer b.socketsMu.Unlock()
	return b.listeners[addr] != nil
}

func (b *broker) syncSocketsEvery() {
	for {
		<-b.clock.after(instanceEvery)
		for _, c := range b.caps {
			if c.Type == "socket" && c.glob != "" {
				b.syncSockets(c)
			}
		}
	}
}

func (b *broker) closeSockets() {
	b.socketsMu.Lock()
	defer b.socketsMu.Unlock()
	for addr, l := range b.listeners {
		l.ln.Close()
		delete(b.listeners, addr)
	}
}

type socketKind struct{ baseKind }

func (socketKind) check(c *capability) error { return c.checkSocket() }

func (socketKind) start(b *broker, c *capability) { b.syncSockets(c) }

func (socketKind) info(c *capability, i *capabilityInfo) { i.GrantedBy = c.GrantedBy }

func (socketKind) live(b *broker, g *grant) error {
	b.syncSockets(g.cap)
	addr := socketAddr(g.cap, g.Params)
	if !b.listening(addr) {
		return fmt.Errorf("Can't listen at %s for %s", addr, g.cap.id())
	}
	g.Socket = filepath.Join(b.cfg.SandboxGrantDir, addr)
	return nil
}
