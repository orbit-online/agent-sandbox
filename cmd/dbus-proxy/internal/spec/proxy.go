package spec

import "fmt"

const (
	ProxyMaxMessage = 4 << 20
	ProxyMaxFDs     = 253
)

// What the specification says to ignore, the proxy refuses: unknown message types and header fields as
// xdg-dbus-proxy does, unknown flags as godbus does.
func ProxyHeader(m *Message, fdsArrived int) error {
	if m.Type > TypeSignal {
		return fmt.Errorf("unknown type %d", m.Type)
	}
	if m.Flags&^KnownFlags != 0 {
		return fmt.Errorf("unknown flags %#x", m.Flags)
	}
	for _, f := range m.Fields {
		if _, known := FieldTypes[f.Code]; !known {
			return fmt.Errorf("unknown field %d", f.Code)
		}
	}
	if f, ok := m.Field(FieldUnixFDs); ok && (f.U32 > ProxyMaxFDs || int(f.U32) > fdsArrived) {
		return fmt.Errorf("%d file descriptors claimed, %d arrived", f.U32, fdsArrived)
	}
	return nil
}

type Outcome int

const (
	Judged Outcome = iota
	Closed
	Waiting
)

func ProxyReads(stream []byte, fdsArrived int) (Outcome, *Message, string) {
	framing, n, why := Frame(stream, ProxyMaxMessage)
	switch framing {
	case Short:
		return Waiting, nil, ""
	case Broken:
		return Closed, nil, why
	}
	m, err := Read(stream[:n])
	if err == nil {
		err = ProxyHeader(m, fdsArrived)
	}
	if err != nil {
		return Closed, m, err.Error()
	}
	return Judged, m, ""
}

const ProxyMaxInspect = 4 << 10

func ProxyArg0(m *Message) (string, bool) {
	sig := ""
	if f, ok := m.Field(FieldSignature); ok {
		sig = f.Str
	}
	if len(m.Body) > ProxyMaxInspect || sig == "" || sig[0] != 's' || CheckBody(m) != nil {
		return "", false
	}
	r := &reader{b: m.Body, order: m.Order}
	s, err := r.str()
	return s, err == nil
}

func ProxyGetVersion(m *Message) (string, bool) {
	sig := ""
	if f, ok := m.Field(FieldSignature); ok {
		sig = f.Str
	}
	if m.Type != TypeCall || m.Str(FieldInterface) != "org.freedesktop.DBus.Properties" || m.Str(FieldMember) != "Get" ||
		sig != "ss" || len(m.Body) > ProxyMaxInspect || CheckBody(m) != nil {
		return "", false
	}
	r := &reader{b: m.Body, order: m.Order}
	iface, err := r.str()
	if err != nil {
		return "", false
	}
	prop, err := r.str()
	return iface, err == nil && prop == "version"
}
