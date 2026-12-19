package judge

import (
	"flag"
	"strings"
	"testing"

	"github.com/godbus/dbus/v5"
	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/gen"
	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/rules"
	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/spec"
	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/wire"
	"pgregory.net/rapid"
)

// models/proxy.als: D1 and D2. The bus is a queue answered in order, so replies and owner changes interleave in any
// order a bus could send them.
func TestJudgeMachine(t *testing.T) {
	// Cheap without sockets, so more sequences by default
	set := false
	flag.Visit(func(f *flag.Flag) { set = set || f.Name == "rapid.checks" })
	if !set {
		old := flag.Lookup("rapid.checks").Value.String()
		_ = flag.Set("rapid.checks", "1000")
		t.Cleanup(func() { _ = flag.Set("rapid.checks", old) })
	}
	rapid.Check(t, func(rt *rapid.T) { rt.Repeat(rapid.StateMachineActions(newJudgeMachine(rt))) })
}

const self = ":1.5"

var (
	peers     = []string{":1.10", ":1.11"}
	wellKnown = []string{"org.test.Talk", "org.test.A", "org.test.B", "org.test.Hidden"}
)

type busMsg func() *dbus.Message

type judgeMachine struct {
	rules       *rules.Rules
	cfg         *spec.Config
	j           *Judge
	hello       bool
	selfTalk    bool // Hello answered: the own name of the client is TALK
	helloSerial uint32
	serial      uint32
	refusals    map[uint32]spec.Verdict
	rewrites    map[uint32]bool
	listNames   map[uint32]bool
	// The bus as the machine plays it
	owner   map[string]string
	owned   map[string]map[string]bool
	watched map[string]int
	queue   []busMsg
	// Whether the call let through went to the bus
	pending map[uint32]bool
}

var configPaths, configIfaces = []string{"/", "/org"}, []string{"org.test.I", "org.test"}

func newJudgeMachine(t *rapid.T) *judgeMachine {
	data := gen.Config(gen.ConfigNames{Name: rapid.SampledFrom(wellKnown),
		Path:   rapid.OneOf(rapid.SampledFrom(configPaths), gen.ObjectPath().Filter(spec.Path)),
		Iface:  rapid.OneOf(rapid.SampledFrom(configIfaces), gen.InterfaceName().Filter(spec.Interface)),
		Member: rapid.OneOf(rapid.SampledFrom([]string{"M", "I"}), gen.MemberName().Filter(spec.Member))}, false).Draw(t, "config")
	cfg, err := spec.ParseConfig(data)
	if err != nil {
		t.Fatalf("Config %s: %v", data, err)
	}
	static, err := rules.Decode(data)
	if err != nil {
		t.Fatal(err)
	}
	m := &judgeMachine{rules: rules.New(static), cfg: cfg, owner: map[string]string{}, owned: map[string]map[string]bool{}}
	m.connect()
	return m
}

func (m *judgeMachine) connect() {
	m.j = New(m.rules, true)
	m.hello, m.selfTalk, m.helloSerial, m.serial = false, false, 0, 0
	m.refusals, m.rewrites, m.listNames = map[uint32]spec.Verdict{}, map[uint32]bool{}, map[uint32]bool{}
	m.watched, m.queue = map[string]int{}, nil
	m.pending = map[uint32]bool{}
}

func parsed(t *rapid.T, msg *dbus.Message, serial uint32) *wire.Message {
	data, err := wire.Encode(msg, serial)
	if err != nil {
		t.Fatal(err)
	}
	w, err := wire.Parse(data)
	if err != nil {
		t.Fatal(err)
	}
	return w
}

func reply(serial uint32, sender string, body ...any) *dbus.Message {
	h := map[dbus.HeaderField]dbus.Variant{dbus.FieldReplySerial: dbus.MakeVariant(serial),
		dbus.FieldDestination: dbus.MakeVariant(self)}
	if sender != "" {
		h[dbus.FieldSender] = dbus.MakeVariant(sender)
	}
	if len(body) > 0 {
		h[dbus.FieldSignature] = dbus.MakeVariant(dbus.SignatureOf(body...))
	}
	return &dbus.Message{Type: dbus.TypeMethodReply, Headers: h, Body: body}
}

func (m *judgeMachine) allowed(dest, path, iface, member string) bool {
	if dest == busName || dest == self {
		return true
	}
	if dest[0] != ':' {
		return m.cfg.Calls(dest, path, iface, member)
	}
	for n := range m.owned[dest] {
		if m.cfg.Calls(n, path, iface, member) {
			return true
		}
	}
	return false
}

// Match rules take effect at once; replies queue.
func (m *judgeMachine) busTakes(t *rapid.T, calls [][]byte) {
	for _, data := range calls {
		c, err := wire.Parse(data)
		if err != nil {
			t.Fatal(err)
		}
		serial, member := c.Serial(), c.Header(dbus.FieldMember)
		arg, _ := arg0(c)
		switch member {
		case "AddMatch", "RemoveMatch":
			// The rule ends in arg0='NAME'
			_, name, _ := strings.Cut(arg, "arg0='")
			name = strings.TrimSuffix(name, "'")
			if member == "AddMatch" {
				m.watched[name]++
			} else {
				m.watched[name]--
			}
			m.queue = append(m.queue, func() *dbus.Message { return reply(serial, busName) })
		case "GetNameOwner":
			m.queue = append(m.queue, func() *dbus.Message {
				if o := m.owner[arg]; o != "" {
					return reply(serial, busName, o)
				}
				return &dbus.Message{Type: dbus.TypeError, Headers: map[dbus.HeaderField]dbus.Variant{
					dbus.FieldReplySerial: dbus.MakeVariant(serial), dbus.FieldSender: dbus.MakeVariant(busName),
					dbus.FieldErrorName: dbus.MakeVariant(ErrNameHasNoOwner)}}
			})
		default:
			t.Fatalf("A call of the proxy's own: %s", member)
		}
	}
}

// Nothing goes while the client is held, as with the reader of the proxy.
func (m *judgeMachine) send(t *rapid.T, msg *dbus.Message) (Action, uint32) {
	if m.j.Held() != nil {
		t.Skip("held")
	}
	m.serial++
	a, err := m.j.FromClient(parsed(t, msg, m.serial))
	if err != nil {
		t.Fatalf("A fresh serial: %v", err)
	}
	m.busTakes(t, a.Calls)
	return a, m.serial
}

func (m *judgeMachine) Hello(t *rapid.T) {
	if m.hello {
		t.Skip("once")
	}
	a, serial := m.send(t, busCall("Hello"))
	if a.Verdict != Forward {
		t.Fatalf("Hello: %v", a.Verdict)
	}
	m.hello, m.helloSerial = true, serial
	m.pending[serial] = true
	m.queue = append(m.queue, func() *dbus.Message { return reply(serial, busName, self) })
}

func (m *judgeMachine) Call(t *rapid.T) {
	if !m.hello {
		t.Skip("no Hello")
	}
	dest := rapid.SampledFrom(append(append([]string{}, wellKnown...), peers...)).Draw(t, "dest")
	a, serial := m.send(t, &dbus.Message{Type: dbus.TypeMethodCall, Headers: map[dbus.HeaderField]dbus.Variant{
		dbus.FieldDestination: dbus.MakeVariant(dest), dbus.FieldPath: dbus.MakeVariant(dbus.ObjectPath("/")),
		dbus.FieldInterface: dbus.MakeVariant("org.test.I"), dbus.FieldMember: dbus.MakeVariant("M")}})
	switch a.Verdict {
	case Forward:
		if !m.allowed(dest, "/", "org.test.I", "M") {
			t.Fatalf("D1: a call to %s passed outside the rules", dest)
		}
		m.pending[serial] = false
	case Replace:
		// The bus answers the Ping of the refusal
		m.rewrites[serial] = true
		m.queue = append(m.queue, func() *dbus.Message { return reply(serial, busName) })
	case Drop:
		t.Fatal("A call awaiting a reply dropped")
	}
}

func (m *judgeMachine) Owner(t *rapid.T) {
	name := rapid.SampledFrom(wellKnown).Draw(t, "name")
	to := rapid.SampledFrom(append([]string{""}, peers...)).Draw(t, "owner")
	from := m.owner[name]
	if from == to {
		t.Skip("same")
	}
	m.owner[name] = to
	if to != "" {
		if m.owned[to] == nil {
			m.owned[to] = map[string]bool{}
		}
		m.owned[to][name] = true
	}
	if m.watched[name] > 0 {
		m.queue = append(m.queue, func() *dbus.Message {
			return &dbus.Message{Type: dbus.TypeSignal, Headers: map[dbus.HeaderField]dbus.Variant{
				dbus.FieldSender: dbus.MakeVariant(busName), dbus.FieldPath: dbus.MakeVariant(busPath),
				dbus.FieldInterface: dbus.MakeVariant(busIface), dbus.FieldMember: dbus.MakeVariant("NameOwnerChanged"),
				dbus.FieldSignature: dbus.MakeVariant(dbus.SignatureOf("", "", ""))}, Body: []any{name, from, to}}
		})
	}
}

func (m *judgeMachine) Answer(t *rapid.T) {
	if len(m.queue) == 0 {
		t.Skip("nothing")
	}
	msg := m.queue[0]()
	m.queue = m.queue[1:]
	m.fromBus(t, msg)
}

func (m *judgeMachine) Reply(t *rapid.T) {
	serial := rapid.Uint32Range(1, m.serial+1).Draw(t, "serial")
	if rapid.Bool().Draw(t, "proxy's own") {
		serial = MaxClientSerial + rapid.Uint32Range(1, 64).Draw(t, "own")
	}
	sender := rapid.SampledFrom(append([]string{busName}, peers...)).Draw(t, "sender")
	if sender == busName && m.listNames[serial] {
		// The bus answers ListNames with its names; the proxy ends a connection whose bus doesn't
		t.Skip("ListNames")
	}
	m.fromBus(t, reply(serial, sender))
}

func (m *judgeMachine) fromBus(t *rapid.T, msg *dbus.Message) {
	m.serial++
	w := parsed(t, msg, m.serial)
	a, err := m.j.FromBus(w)
	if err != nil {
		t.Fatal(err)
	}
	m.busTakes(t, a.Calls)
	sender := w.Header(dbus.FieldSender)
	if rs, ok := w.ReplySerial(); ok && sender == busName && m.rewrites[rs] {
		// The reply of the bus to the Ping of a refusal, or a forged one in its place
		delete(m.rewrites, rs)
		m.checkRefusal(t, rs, a)
		return
	}
	if rs, ok := w.ReplySerial(); ok && a.Verdict == Replace {
		// A ListNames reply, filtered
		if toBus, ok := m.pending[rs]; !ok || !toBus || sender != busName {
			t.Fatalf("D2: a reply to %d made up for the client unasked", rs)
		}
		delete(m.pending, rs)
		delete(m.listNames, rs)
		return
	}
	if a.Verdict != Forward {
		return
	}
	if rs, ok := w.ReplySerial(); ok {
		toBus, ok := m.pending[rs]
		if !ok || rs > MaxClientSerial {
			t.Fatalf("D2: a reply to %d reached the client unasked", rs)
		}
		if toBus && w.Header(dbus.FieldSender) != busName {
			t.Fatalf("D2: %s's reply to a call to the bus reached the client", w.Header(dbus.FieldSender))
		}
		delete(m.pending, rs)
		if name, _ := arg0(w); rs == m.helloSerial && name == self {
			m.selfTalk = true
		}
		return
	}
	if name, _ := arg0(w); m.cfg.Level(name) < spec.See {
		t.Fatalf("D1: NameOwnerChanged of %s passed outside the rules", name)
	}
}

func (m *judgeMachine) Check(t *rapid.T) {}
