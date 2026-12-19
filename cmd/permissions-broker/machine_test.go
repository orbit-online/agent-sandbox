package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"pgregory.net/rapid"
)

// models/protocol_events.als and protocol_system.als against the broker
func TestBrokerMachine(t *testing.T) {
	f := newFixture(t)
	rapidDefault(t, "rapid.checks", "150")
	// The model looks for instances at requests, answers and grants only
	old := instanceEvery
	instanceEvery = 1000 * time.Hour
	t.Cleanup(func() { instanceEvery = old })
	rapid.Check(t, func(rt *rapid.T) {
		actions := rapid.StateMachineActions(newMachine(rt, f))
		// Repeat picks actions evenly: each name here adds a share to its action
		for _, a := range []string{"Request", "Request", "Request", "NotifyAllow", "WindowAnswer", "Share", "LockWatched",
			"Restart", "Instances", "Connect", "Connect"} {
			actions[a+strconv.Itoa(len(actions))] = actions[a]
		}
		rt.Repeat(actions)
	})
}

func rapidDefault(t *testing.T, name, value string) {
	set := os.Getenv(strings.ToUpper(strings.ReplaceAll(name, ".", "_"))) != ""
	flag.Visit(func(f *flag.Flag) { set = set || f.Name == name })
	if set {
		return
	}
	old := flag.Lookup(name).Value.String()
	_ = flag.Set(name, value)
	t.Cleanup(func() { _ = flag.Set(name, old) })
}

type machine struct {
	w          *world
	m          *model
	b          *broker
	clk        *fakeClock
	view       *clockView
	n          *notifier
	caps       map[string]*capability
	ev         *events
	tags       int
	otherLocks map[string]func()
	conns      []*openConn
	names      []string
}

func newMachine(t *rapid.T, f *fixture) *machine {
	w := newWorld(t, f)
	mc := &machine{w: w, clk: newFakeClock(), caps: w.capabilities(), ev: &events{ended: map[string]bool{}},
		otherLocks: map[string]func(){}}
	others := rapid.SliceOfNDistinct(rapid.Custom(drawInstanceName), 1, 3, rapid.ID[string]).
		Filter(func(ns []string) bool { return !slices.Contains(ns, "a") && !slices.Contains(ns, "b") }).Draw(t, "instances")
	mc.names = append([]string{"a", "b"}, others...)
	mc.m = newModel(mc.clk.now(), worldOracle(mc.caps), w.ceiling(), w.cfg.Grants)
	mc.setListed([]string{"a", "b"})
	mc.startBroker(t)
	t.Cleanup(func() {
		for _, c := range mc.conns {
			c.conn.Close()
		}
		mc.b.endAll("test over")
		mc.b.closeSockets()
	})
	return mc
}

// P12
func (mc *machine) startBroker(t *rapid.T) {
	mc.n = &notifier{calls: make(chan *askCall, 8)}
	b, err := newBroker(mc.w.cfg, mc.caps, mc.w.sb, mc.n.ask)
	if err != nil {
		mc.w.t.Fatal(err)
	}
	mc.view = mc.clk.view()
	b.clock = mc.view
	mc.b = b
	mc.watch()
	before := mc.grantedCount()
	reqLn, ctlLn, err := b.start()
	if err != nil {
		mc.w.t.Fatal(err)
	}
	reqLn.Close()
	ctlLn.Close()
	made, m := mc.grantedSince(before), mc.m
	m.listen()
	n := 0
	for _, k := range m.standing {
		if len(m.reach(k.cap, decode(k.params))) > 0 || !m.lockFree(k.cap, decode(k.params)) {
			continue
		}
		if n == len(made) {
			mc.fatalf(t, "Standing grant %v not granted at start: made %v", k, made)
		}
		m.grant(made[n], k.cap, k.params, "standing")
		n++
	}
	if n != len(made) {
		mc.fatalf(t, "Grants made at start %v, want %d", made, n)
	}
}

func (mc *machine) setListed(names []string) {
	mc.w.setInstances([]*capability{mc.caps[capVM], mc.caps[capConsole]}, names)
	clear(mc.m.listed)
	for _, n := range names {
		mc.m.listed[n] = true
	}
}

type events struct {
	mu      sync.Mutex
	ch      chan []byte
	granted []string
	ended   map[string]bool
}

func (mc *machine) watch() {
	mc.ev.ch = make(chan []byte, 4096)
	mc.b.mu.Lock()
	mc.b.watches[mc.ev.ch] = true
	mc.b.mu.Unlock()
}

// Under ev.mu
func (ev *events) drain() {
	for {
		select {
		case line := <-ev.ch:
			var e struct{ Event, ID string }
			_ = json.Unmarshal(line, &e)
			switch e.Event {
			case "granted":
				ev.granted = append(ev.granted, e.ID)
			case "ended":
				ev.ended[e.ID] = true
			}
		default:
			return
		}
	}
}

func (mc *machine) grantedSince(n int) []string {
	mc.ev.mu.Lock()
	defer mc.ev.mu.Unlock()
	mc.ev.drain()
	return slices.Clone(mc.ev.granted[n:])
}

func (mc *machine) grantedCount() int {
	mc.ev.mu.Lock()
	defer mc.ev.mu.Unlock()
	mc.ev.drain()
	return len(mc.ev.granted)
}

var hexID = regexp.MustCompile(`\b[0-9a-f]{16}\b`)

// A string of a boundary length reads in a failure as a character and its count
func compressRuns(s string) string {
	var b strings.Builder
	r := []rune(s)
	for i := 0; i < len(r); {
		j := i
		for j < len(r) && r[j] == r[i] {
			j++
		}
		if j-i > 16 {
			fmt.Fprintf(&b, "%c×%d", r[i], j-i)
		} else {
			b.WriteString(string(r[i:j]))
		}
		i = j
	}
	return b.String()
}

// rapid shrinks a failure only while each replay fails with the same message: no directory of the iteration, no
// random ids
func (mc *machine) fatalf(t *rapid.T, format string, args ...any) {
	t.Helper()
	msg := compressRuns(strings.ReplaceAll(fmt.Sprintf(format, args...), mc.w.dir, "…"))
	t.Fatal(hexID.ReplaceAllStringFunc(msg, func(id string) string {
		if g := mc.m.grants[id]; g != nil {
			return "g" + strconv.Itoa(g.seq)
		}
		return "<id>"
	}))
}

func (mc *machine) waitFor(t *rapid.T, what string, cond func() bool) {
	for deadline := time.Now().Add(settle); !cond(); time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			mc.fatalf(t, "Waited for %s", what)
		}
	}
}

// The broker sends ended once the end is done: connections closed, mounts detached
func (mc *machine) waitEnded(t *rapid.T, ids ...string) {
	for _, id := range ids {
		mc.waitFor(t, "the end of grant "+id, func() bool {
			mc.ev.mu.Lock()
			defer mc.ev.mu.Unlock()
			mc.ev.drain()
			return mc.ev.ended[id]
		})
	}
}

func (mc *machine) waitDone(t *rapid.T, p *refPending) response {
	select {
	case res := <-p.done:
		return res
	case <-time.After(settle):
		mc.fatalf(t, "Request %s (%s %s) not answered", p.tag, p.cap, p.params)
		return response{}
	}
}
