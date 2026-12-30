// Package judge holds the state of one client connection and decides what becomes of each message, without I/O. One
// mutex covers everything a verdict reads or writes.
package judge

import (
	"fmt"
	"sync"

	"github.com/godbus/dbus/v5"
	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/rules"
	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/wire"
)

// The limit applies separately to each direction.
const MaxPendingReplies = 8192

type Verdict int

const (
	Forward Verdict = iota
	Drop
	Replace
)

// Calls go to the bus after the message.
type Action struct {
	Verdict Verdict
	Message []byte
	Calls   [][]byte
	Refused string // Also set when the refused message is dropped for wanting no reply
	Name    string // Set when the policy of this name, the first argument of a bus call, refused the call
}

// Action.Refused of a NameHasOwner of a hidden name: no error, a reply of false.
const AnsweredFalse = "false"

var (
	forwarded = Action{}
	dropped   = Action{Verdict: Drop}
)

func replaced(data []byte, err error) (Action, error) {
	if err != nil {
		return Action{}, err
	}
	return Action{Verdict: Replace, Message: data}, nil
}

type expectKind int

const (
	expectNormal expectKind = iota
	expectHello
	expectListNames // ListNames or ListActivatableNames, whose reply is filtered
	expectRewrite   // A refused call sent as a Ping, whose reply is swapped for the refusal
	expectFakeMatch // An AddMatch of the proxy
	expectFakeOwner // A GetNameOwner of the proxy
)

// fromBus: a call to the bus driver, which takes its reply only from the bus. sync: a GetNameOwner of the proxy that
// holds the client.
type expect struct {
	kind    expectKind
	name    string
	rewrite *dbus.Message
	fromBus bool
	sync    bool
}

type peerCall struct {
	caller string
	serial uint32
}

type Judge struct {
	rules   *rules.Rules
	unixFDs bool

	mu         sync.Mutex
	awaitBus   map[uint32]expect // By serial of the client or of the proxy
	awaitPeer  map[peerCall]struct{}
	names      *nameTable
	fakeSerial uint32
	helloSeen  bool
	synced     chan struct{}
	syncing    int
}

func New(r *rules.Rules, unixFDs bool) *Judge {
	return &Judge{rules: r, unixFDs: unixFDs, awaitBus: map[uint32]expect{}, awaitPeer: map[peerCall]struct{}{},
		names: newNameTable(), fakeSerial: MaxClientSerial}
}

// Called with mu held. Overwriting a serial that awaits its reply would let the reply to one call be judged as the
// reply to another.
func (j *Judge) expectFromBus(serial uint32, e expect) error {
	if _, ok := j.awaitBus[serial]; ok {
		return fmt.Errorf("Serial %d reused while its call awaits a reply", serial)
	}
	if len(j.awaitBus) >= MaxPendingReplies {
		return fmt.Errorf("Too many calls awaiting replies")
	}
	j.awaitBus[serial] = e
	return nil
}

// Called with mu held.
func (j *Judge) fakeCall(out *[][]byte, m *dbus.Message, e expect) error {
	if j.fakeSerial == ^uint32(0) {
		return fmt.Errorf("Out of serials for the proxy's own calls")
	}
	j.fakeSerial++
	e.fromBus = true
	data, err := wire.Encode(m, j.fakeSerial)
	if err != nil {
		return err
	}
	if err := j.expectFromBus(j.fakeSerial, e); err != nil {
		return err
	}
	*out = append(*out, data)
	return nil
}

// Called with mu held.
func (j *Judge) lookup(name string) (rules.Policy, []*rules.Filter) {
	return j.names.lookup(j.rules, name)
}
