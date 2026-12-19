package judge

import (
	"strings"
	"testing"

	"github.com/godbus/dbus/v5"
	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/rules"
	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/wire"
)

func refusal(t *testing.T, j *Judge, m *wire.Message) string {
	t.Helper()
	a, err := j.FromClient(m)
	if err != nil {
		t.Fatal(err)
	}
	if a.Verdict != Replace {
		return ""
	}
	return j.awaitBus[m.Serial()].rewrite.Headers[dbus.FieldErrorName].Value().(string)
}

func fakeEncoded(t *testing.T, msg *dbus.Message, serial uint32) *wire.Message {
	t.Helper()
	data, err := wire.Encode(msg, serial)
	if err != nil {
		t.Fatal(err)
	}
	m, err := wire.Parse(data)
	if err != nil {
		t.Fatal(err)
	}
	return m
}

func driverCall(t *testing.T, serial uint32, iface, member string, args ...any) *wire.Message {
	t.Helper()
	m := busCall(member, args...)
	if iface == "" {
		delete(m.Headers, dbus.FieldInterface)
	} else {
		m.Headers[dbus.FieldInterface] = dbus.MakeVariant(iface)
	}
	return fakeEncoded(t, m, serial)
}

// UpdateActivationEnvironment sets the environment, LD_PRELOAD included, of every service the bus activates later,
// and the interface of the bus driver may grow.
func TestBusDriverDefaultDeny(t *testing.T) {
	rs, err := rules.Decode([]byte(`{"org.test.A": {"policy": "own"}}`))
	if err != nil {
		t.Fatal(err)
	}
	r := rules.New(rs)
	j := New(r, false)
	for i, member := range []string{"UpdateActivationEnvironment", "ReloadConfig", "GetMachineId", "Ping",
		"GetAllMatchRules", "Frobnicate"} {
		m := driverCall(t, uint32(10+i), busIface, member, map[string]string{"LD_PRELOAD": "/tmp/x.so"})
		if got := refusal(t, j, m); got != ErrAccessDenied {
			t.Errorf("%s: %q", member, got)
		}
	}
}

// The default of verdict refuses these too; this pins the guard that comes before any rule.
func TestMonitoringGuard(t *testing.T) {
	for i, c := range []struct{ iface, member string }{
		{"org.freedesktop.DBus.Monitoring", "BecomeMonitor"}, {"org.freedesktop.DBus.Monitoring", "Other"},
		{busIface, "BecomeMonitor"}, {"", "BecomeMonitor"},
	} {
		if !readsOthersTraffic(driverCall(t, uint32(10+i), c.iface, c.member, []string{}, uint32(0))) {
			t.Errorf("%s.%s passed the monitoring guard", c.iface, c.member)
		}
	}
	for i, c := range []struct{ iface, member string }{
		{"org.freedesktop.DBus.Peer", "BecomeMonitor"}, {busIface, "GetId"},
	} {
		if readsOthersTraffic(driverCall(t, uint32(20+i), c.iface, c.member)) {
			t.Errorf("%s.%s taken for monitoring", c.iface, c.member)
		}
	}
}

func TestBusIntrospectable(t *testing.T) {
	j := testJudge(t, `{}`)
	if got := refusal(t, j, driverCall(t, 10, "org.freedesktop.DBus.Introspectable", "Introspect")); got != "" {
		t.Errorf("Introspect refused: %q", got)
	}
}

// Decoded, the string array would cost half a million allocations.
func TestInspectCap(t *testing.T) {
	j := testJudge(t, `{}`)
	big := make([]string, (wire.MaxMessageSize-1024)/8)
	m := driverCall(t, 10, busIface, "AddMatch", big)
	if allocs := testing.AllocsPerRun(1, func() { m.DecodeBody(maxInspectBody); arg0(m) }); allocs > 100 {
		t.Errorf("Inspecting a large body took %v allocations", allocs)
	}
	if got := refusal(t, j, m); got != ErrAccessDenied {
		t.Errorf("AddMatch of a string array: %q", got)
	}
	// With its length and nul, a rule of 4 KiB is past the cap
	rule := "type='signal',arg0='" + strings.Repeat("x", 4<<10) + "'"
	if got := refusal(t, j, driverCall(t, 11, busIface, "AddMatch", rule)); got != ErrAccessDenied {
		t.Errorf("AddMatch past the cap: %q", got)
	}
	if got := refusal(t, j, driverCall(t, 12, busIface, "AddMatch", rule[:4000]+"'")); got != "" {
		t.Errorf("AddMatch under the cap: %q", got)
	}
}
