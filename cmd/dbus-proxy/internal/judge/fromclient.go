package judge

import (
	"fmt"

	"github.com/godbus/dbus/v5"
	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/rules"
	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/wire"
)

// After get_dbus_method_handler of xdg-dbus-proxy.
type verdict int

const (
	pass verdict = iota
	deny
	hide
	filterHasOwner
	filterGetOwner
	validateOwn
	validateSee
	validateTalk
	validateMatch
	filterNameList
)

func generatesReply(m *wire.Message) bool {
	return m.Type == dbus.TypeMethodCall && m.Flags&dbus.FlagNoReplyExpected == 0
}

func isReply(m *wire.Message) bool {
	return m.Type == dbus.TypeMethodReply || m.Type == dbus.TypeError
}

func isBusCall(m *wire.Message) bool {
	return m.Type == dbus.TypeMethodCall && m.Header(dbus.FieldDestination) == busName &&
		m.Header(dbus.FieldInterface) == busIface
}

// Refused whatever the rules. The bus resolves a call without an interface by its member, so those count too.
func readsOthersTraffic(m *wire.Message) bool {
	if m.Type != dbus.TypeMethodCall || m.Header(dbus.FieldDestination) != busName {
		return false
	}
	iface, member := m.Header(dbus.FieldInterface), m.Header(dbus.FieldMember)
	if iface == "org.freedesktop.DBus.Monitoring" || (member == "BecomeMonitor" && (iface == "" || iface == busIface)) {
		return true
	}
	if member == "AddMatch" && (iface == "" || iface == busIface) {
		rule, ok := arg0(m)
		return !ok || isEavesdrop(rule)
	}
	return false
}

func (j *Judge) verdict(m *wire.Message) verdict {
	dest := m.Header(dbus.FieldDestination)
	p, fs := j.lookup(dest)
	if p < rules.See {
		return hide
	}
	if p < rules.Talk {
		return deny
	}
	iface, member := m.Header(dbus.FieldInterface), m.Header(dbus.FieldMember)
	if dest != busName {
		if p == rules.Own || rules.AnyMatches(fs, rules.Call, m.Header(dbus.FieldPath), iface, member) {
			return pass
		}
		return deny
	}
	if m.Type == dbus.TypeMethodCall && iface == "org.freedesktop.DBus.Introspectable" {
		return pass
	}
	if !isBusCall(m) {
		return deny
	}
	switch member {
	case "AddMatch":
		return validateMatch
	case "Hello", "RemoveMatch", "GetId":
		return pass
	case "RequestName", "ReleaseName", "ListQueuedOwners":
		return validateOwn
	case "NameHasOwner":
		return filterHasOwner
	case "GetNameOwner":
		return filterGetOwner
	case "GetConnectionUnixProcessID", "GetConnectionCredentials", "GetAdtAuditSessionData",
		"GetConnectionSELinuxSecurityContext", "GetConnectionUnixUser":
		return validateSee
	case "StartServiceByName":
		return validateTalk
	case "ListNames", "ListActivatableNames":
		return filterNameList
	}
	// UpdateActivationEnvironment, BecomeMonitor and whatever the bus adds later
	return deny
}

func (j *Judge) version(m *wire.Message) (uint32, bool) {
	if m.Type != dbus.TypeMethodCall || m.Header(dbus.FieldInterface) != "org.freedesktop.DBus.Properties" ||
		m.Header(dbus.FieldMember) != "Get" {
		return 0, false
	}
	sig, _ := m.Headers[dbus.FieldSignature].Value().(dbus.Signature)
	if sig.String() != "ss" || !m.DecodeBody(maxInspectBody) || m.Body[1] != "version" {
		return 0, false
	}
	_, fs := j.lookup(m.Header(dbus.FieldDestination))
	return rules.VersionOf(fs, m.Header(dbus.FieldPath), m.Body[0].(string))
}

func (j *Judge) arg0Policy(m *wire.Message) rules.Policy {
	name, ok := arg0(m)
	if !ok || name == "" {
		return rules.None
	}
	p, _ := j.lookup(name)
	return p
}

// An error ends the connection.
func (j *Judge) FromClient(m *wire.Message) (Action, error) {
	if m.Serial() > MaxClientSerial {
		return Action{}, fmt.Errorf("Client serial %d is in the proxy's range", m.Serial())
	}
	if len(m.FDs()) > 0 && !j.unixFDs {
		return Action{}, fmt.Errorf("File descriptors from a client that didn't negotiate them")
	}
	j.mu.Lock()
	defer j.mu.Unlock()
	var calls [][]byte
	a, err := j.judgeClient(m, &calls)
	a.Calls = calls
	return a, err
}

func (j *Judge) judgeClient(m *wire.Message, fakes *[][]byte) (Action, error) {
	if isReply(m) {
		rs, _ := m.ReplySerial()
		call := peerCall{m.Header(dbus.FieldDestination), rs}
		if _, ok := j.awaitPeer[call]; !ok {
			return dropped, nil
		}
		delete(j.awaitPeer, call)
		return forwarded, nil
	}
	var asked string // The first argument of a bus call, once its policy refuses the call
	answer := func(refused string, reply *dbus.Message) (Action, error) {
		a, err := dropped, error(nil)
		// Without a reply expected, a Ping would await the reply of the bus forever
		if generatesReply(m) {
			a, err = j.rewrite(m, reply)
		}
		a.Refused, a.Name = refused, asked
		return a, err
	}
	refuse := func(name string) (Action, error) { return answer(name, errorReply(m.Serial(), name)) }
	if _, ok := m.ReplySerial(); ok {
		// Only a reply carries a reply serial (CVE-2026-94422)
		return refuse(ErrAccessDenied)
	}
	if m.Type == dbus.TypeMethodCall && m.Header(dbus.FieldDestination) == "" {
		// The bus refuses them, or delivers them to monitors only; the proxy doesn't rely on that
		return refuse(ErrAccessDenied)
	}
	if readsOthersTraffic(m) {
		return refuse(ErrAccessDenied)
	}
	kind := expectNormal
	hello := isBusCall(m) && m.Header(dbus.FieldMember) == "Hello"
	if hello {
		if j.helloSeen {
			// The bus would end the connection. Refused here, the reply to a second Hello can't pass for that of
			// the first.
			return refuse(ErrAccessDenied)
		}
		kind = expectHello
	}
	if n, ok := j.version(m); ok {
		// Answered in place of the owner, through a Ping as refusals are
		if !generatesReply(m) {
			return dropped, nil
		}
		return j.rewrite(m, versionReply(m.Serial(), n))
	}
	v := j.verdict(m)
	switch v {
	case filterHasOwner, filterGetOwner:
		if j.arg0Policy(m) < rules.See {
			asked, _ = arg0(m)
			if v == filterGetOwner {
				return refuse(ErrNameHasNoOwner)
			}
			return answer(AnsweredFalse, boolReply(m.Serial(), false))
		}
	case validateMatch:
		// Eavesdropping is refused above
	case validateOwn, validateSee, validateTalk:
		need := map[verdict]rules.Policy{validateOwn: rules.Own, validateSee: rules.See, validateTalk: rules.Talk}[v]
		if p := j.arg0Policy(m); p < need {
			asked, _ = arg0(m)
			if p < rules.See {
				v = hide
			} else {
				v = deny
			}
		}
	case filterNameList:
		kind = expectListNames
	}
	switch v {
	case hide:
		dest := m.Header(dbus.FieldDestination)
		if (dest != "" && dest[0] == ':') || m.Flags&dbus.FlagNoAutoStart != 0 {
			return refuse(ErrNameHasNoOwner)
		}
		return refuse(ErrServiceUnknown)
	case deny:
		return refuse(ErrAccessDenied)
	}
	if generatesReply(m) {
		e := expect{kind: kind, fromBus: m.Header(dbus.FieldDestination) == busName}
		if err := j.expectFromBus(m.Serial(), e); err != nil {
			return Action{}, err
		}
	} else if _, ok := j.awaitBus[m.Serial()]; ok && m.Type == dbus.TypeMethodCall {
		// The bus driver answers some calls that expect no reply with an error. One on a serial awaiting a reply
		// would answer the other call.
		return Action{}, fmt.Errorf("Serial %d reused while its call awaits a reply", m.Serial())
	}
	if hello && !j.helloSeen {
		j.helloSeen = true
		return forwarded, j.initialNameOps(fakes)
	}
	return forwarded, nil
}

func (j *Judge) rewrite(m *wire.Message, reply *dbus.Message) (Action, error) {
	data, err := wire.Encode(ping(m.Flags), m.Serial())
	if err != nil {
		return Action{}, err
	}
	if err := j.expectFromBus(m.Serial(), expect{kind: expectRewrite, rewrite: reply, fromBus: true}); err != nil {
		return Action{}, err
	}
	return Action{Verdict: Replace, Message: data}, nil
}

func (j *Judge) initialNameOps(fakes *[][]byte) error {
	return j.lookupNames(j.rules.Names(), fakes)
}
