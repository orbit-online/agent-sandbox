package spec

import "regexp"

// Policy levels, each implying the ones before it, as in xdg-dbus-proxy.
type Level int

const (
	None Level = iota
	See
	Talk
	Own
)

// What the model of the caller knows of one connection.
type Rules interface {
	// A unique name gets the highest level of the names the proxy saw it own, and the own name of the client TALK
	// once its Hello is answered.
	Level(name string) Level
	Calls(name, path, iface, member string) bool
	Version(name, path, iface string) (uint32, bool)
	// Whether a call from caller with serial awaits a reply of the client
	Asked(caller string, serial uint32) bool
	// Whether a call of the client with serial awaits its reply from the bus side
	Awaiting(serial uint32) bool
	HelloSent() bool
}

type Kind int

const (
	Forward Kind = iota
	Refuse       // With Error, which the proxy sends the client
	Drop
	End
)

type Verdict struct {
	Kind    Kind
	Error   string // For Refuse: the error, FalseReply or VersionReply
	Version uint32 // For VersionReply
	ToBus   bool   // For Forward: a call to the bus driver
}

const (
	AccessDenied   = "org.freedesktop.DBus.Error.AccessDenied"
	NameHasNoOwner = "org.freedesktop.DBus.Error.NameHasNoOwner"
	ServiceUnknown = "org.freedesktop.DBus.Error.ServiceUnknown"
	// NameHasOwner of a hidden name: a reply of false the proxy makes up
	FalseReply = "false"
	// Properties.Get of a version the rules give: the proxy answers, the owner is never asked
	VersionReply = "version"

	DriverName = "org.freedesktop.DBus"
	BusIface   = "org.freedesktop.DBus"
	// Serials above it belong to the proxy, as in xdg-dbus-proxy
	MaxClientSerial = ^uint32(0) - 65536
)

// As is_eavesdrop of xdg-dbus-proxy.
var eavesdrop = regexp.MustCompile(`eavesdrop[ \t\n\r]*=`)

// The methods of the bus driver that pass, with the policy their first argument needs. Any other method, on any
// interface but Introspectable, is refused.
var Driver = map[string]Level{
	"Hello": None, "AddMatch": None, "RemoveMatch": None, "GetId": None, "ListNames": None,
	"ListActivatableNames": None, "RequestName": Own, "ReleaseName": Own, "ListQueuedOwners": Own,
	"NameHasOwner": See, "GetNameOwner": See, "GetConnectionUnixProcessID": See, "GetConnectionCredentials": See,
	"GetAdtAuditSessionData": See, "GetConnectionSELinuxSecurityContext": See, "GetConnectionUnixUser": See,
	"StartServiceByName": Talk,
}

func ProxyVerdict(m *Message, r Rules) Verdict {
	if m.Serial > MaxClientSerial {
		return Verdict{Kind: End}
	}
	dest, iface, member := m.Str(FieldDestination), m.Str(FieldInterface), m.Str(FieldMember)
	if m.Type == TypeReturn || m.Type == TypeError {
		rs, _ := m.Field(FieldReplySerial)
		if r.Asked(dest, rs.U32) {
			return Verdict{Kind: Forward}
		}
		return Verdict{Kind: Drop}
	}
	reply := m.Type == TypeCall && m.Flags&FlagNoReplyExpected == 0
	refuse := func(err string) Verdict {
		switch {
		case !reply:
			return Verdict{Kind: Drop}
		case r.Awaiting(m.Serial):
			return Verdict{Kind: End}
		}
		return Verdict{Kind: Refuse, Error: err}
	}
	if _, ok := m.Field(FieldReplySerial); ok {
		return refuse(AccessDenied)
	}
	call := m.Type == TypeCall
	if call && dest == "" {
		return refuse(AccessDenied)
	}
	toDriver := call && dest == DriverName
	driverIface := iface == "" || iface == BusIface
	arg0, hasArg0 := ProxyArg0(m)
	switch {
	case toDriver && (iface == "org.freedesktop.DBus.Monitoring" || member == "BecomeMonitor" && driverIface):
		return refuse(AccessDenied)
	case toDriver && member == "AddMatch" && driverIface && (!hasArg0 || eavesdrop.MatchString(arg0)):
		return refuse(AccessDenied)
	case toDriver && iface == BusIface && member == "Hello" && r.HelloSent():
		return refuse(AccessDenied)
	}
	if of, ok := ProxyGetVersion(m); ok {
		if n, ok := r.Version(dest, m.Str(FieldPath), of); ok {
			answer := refuse(VersionReply)
			answer.Version = n
			return answer
		}
	}
	level := func(name string) Level {
		if name == "" || name == DriverName {
			return Talk
		}
		return r.Level(name)
	}
	hide := func() Verdict {
		if dest != "" && dest[0] == ':' || m.Flags&FlagNoAutoStart != 0 {
			return refuse(NameHasNoOwner)
		}
		return refuse(ServiceUnknown)
	}
	forward := func(toBus bool) Verdict {
		// Any call: the bus answers some that expect no reply too
		if call && r.Awaiting(m.Serial) {
			return Verdict{Kind: End}
		}
		return Verdict{Kind: Forward, ToBus: toBus}
	}
	p := level(dest)
	switch {
	case p < See:
		return hide()
	case p < Talk:
		return refuse(AccessDenied)
	case dest != DriverName:
		if p == Own || dest == "" || r.Calls(dest, m.Str(FieldPath), iface, member) {
			return forward(false)
		}
		return refuse(AccessDenied)
	case call && iface == "org.freedesktop.DBus.Introspectable":
		return forward(true)
	}
	need, known := Driver[member]
	if !call || iface != BusIface || !known {
		return refuse(AccessDenied)
	}
	a := None
	if hasArg0 && arg0 != "" {
		a = level(arg0)
	}
	switch {
	case member == "NameHasOwner" && a < See:
		return refuse(FalseReply)
	case member == "GetNameOwner" && a < See:
		return refuse(NameHasNoOwner)
	case a < need && a < See:
		return hide()
	case a < need:
		return refuse(AccessDenied)
	}
	return forward(true)
}
