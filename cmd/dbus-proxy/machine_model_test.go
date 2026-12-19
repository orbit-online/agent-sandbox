package main

import (
	"fmt"
	"slices"
	"sort"
	"strings"

	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/gen"
	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/rules"
	"pgregory.net/rapid"
)

const (
	lazyName  = "org.test.Lazy"
	sigIface  = "org.test.Sig"
	sigMatch  = "type='signal',interface='org.test.Sig'"
	pingMatch = "type='signal',interface='org.test.Sig',member='Ping'"
)

var configNames = gen.ConfigNames{Name: rapid.SampledFrom(allNames), Path: rapid.SampledFrom(configPaths),
	Iface: rapid.SampledFrom(configIfaces), Member: rapid.SampledFrom([]string{"Echo", "Other", "Ping", "Iface"})}

var configPaths, configIfaces = []string{"/org/test", "/org", "/"}, []string{svcIface, sigIface, "org.test"}

var (
	svcNames    = []string{"org.test.Talk", "org.test.Call", "org.test.See", "org.test.Hidden", lazyName}
	clientNames = []string{"org.test.Own", "org.test.Talk", "org.test.Hidden"}
	allNames    = append(append([]string{}, svcNames...), "org.test.Own")
)

type refID struct {
	policy rules.Policy
	owned  []string
}

type busKey struct {
	caller string
	serial uint32
	callee string
}

type peerKey struct {
	caller string
	serial uint32
}

type refCall struct {
	to, tok string // to is a role, or "bus"
}

type refClient struct {
	role            string
	helloed, closed bool
	table           map[string]*refID
	pending         map[uint32]refCall
	peer            map[peerKey]bool
	sent            []uint32
	matches         map[string]int
}

type refIncoming struct {
	from   string
	serial uint32
	tok    string
}

type refSvc struct {
	role string
	in   []refIncoming
	out  map[uint32]refCall
}

// The model reuses the rule matching of internal/rules, which its tests check against internal/spec, and models what
// changes over time. Unique names are the roles of the parties (svc0, c1); well-known names have dots.
type model struct {
	rules   *rules.Rules
	static  *rules.Set
	owners  map[string]string // Well-known name to role
	clients map[string]*refClient
	svcs    map[string]*refSvc
	lazy    []peerKey // StartServiceByName calls waiting for an owner of org.test.Lazy
	// The calls between connections the bus awaits a reply to: it refuses another with the same caller, serial and
	// callee, and forgets one when the callee answers or either leaves
	busPending map[busKey]bool
	// What each party should receive in this step
	want map[string][]string
}

func newModel(cfg []byte) *model {
	rs, err := rules.Decode(cfg)
	if err != nil {
		panic(err)
	}
	return &model{rules: rules.New(rs), static: rs, owners: map[string]string{}, clients: map[string]*refClient{}, svcs: map[string]*refSvc{},
		want: map[string][]string{}, busPending: map[busKey]bool{}}
}

func (m *model) newClient(role string) *refClient {
	c := &refClient{role: role, table: map[string]*refID{},
		pending: map[uint32]refCall{}, peer: map[peerKey]bool{}, matches: map[string]int{}}
	m.clients[role] = c
	return c
}

func (c *refClient) id(role string) *refID {
	e := c.table[role]
	if e == nil {
		e = &refID{}
		c.table[role] = e
	}
	return e
}

func (c *refClient) raise(role string, p rules.Policy) {
	if e := c.id(role); p > e.policy {
		e.policy = p
	}
}

func (c *refClient) addOwned(role, name string) {
	if role == "" || role == busName {
		return
	}
	if e := c.id(role); !slices.Contains(e.owned, name) {
		e.owned = append(e.owned, name)
	}
}

func (m *model) lookup(c *refClient, name string) (rules.Policy, []*rules.Filter) {
	var p rules.Policy
	var fs []*rules.Filter
	switch {
	case name == "":
		return rules.Talk, []*rules.Filter{rules.MatchAll(rules.Talk)}
	case strings.Contains(name, "."):
		p, fs = m.rules.Lookup(name)
	default:
		e := c.table[name]
		if e == nil {
			return rules.None, nil
		}
		p = e.policy
		if p > rules.None {
			fs = append(fs, rules.MatchAll(p))
		}
		for _, o := range e.owned {
			op, ofs := m.rules.Lookup(o)
			p = max(p, op)
			fs = append(fs, ofs...)
		}
	}
	return p, fs
}

func (m *model) watches(name string) bool {
	return slices.Contains(m.rules.Names(), name)
}

func (m *model) lookupNames(c *refClient, names []string) {
	for _, n := range names {
		c.addOwned(m.owners[n], n)
	}
}

func (m *model) registered() []*refClient {
	var out []*refClient
	for _, r := range mapsKeys(m.clients) {
		if c := m.clients[r]; c.helloed && !c.closed {
			out = append(out, c)
		}
	}
	return out
}

func mapsKeys[V any](mp map[string]V) []string {
	out := make([]string, 0, len(mp))
	for k := range mp {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

// rec records what a party should receive in this step:
//
//	R <tok> <sender> <body>   a method return to its call
//	E <tok> <sender> <error>  an error reply
//	C <member> <tok> <sender> -> <dest>
//	S <member> <sender> -> <dest or *> <body>
func (m *model) rec(role string, format string, args ...any) {
	m.want[role] = append(m.want[role], fmt.Sprintf(format, args...))
}

func (m *model) busNames() []string {
	out := []string{busName, "obs"}
	// The test binary the bus started for org.test.Lazy never connects
	for r := range m.svcs {
		out = append(out, r)
	}
	for _, c := range m.registered() {
		out = append(out, c.role)
	}
	for n := range m.owners {
		out = append(out, n)
	}
	sort.Strings(out)
	return out
}
