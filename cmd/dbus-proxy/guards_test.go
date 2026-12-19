package main

import (
	"os"
	"strings"
	"testing"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/judge"
	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/wire"
	"golang.org/x/sys/unix"
)

func TestClientSerials(t *testing.T) {
	bus := startBus(t)
	addr := startProxy(t, bus)
	for _, serial := range []uint32{judge.MaxClientSerial + 1, 0} {
		rc := rawConnect(t, addr)
		rc.send(serial, busCall("GetId"))
		if !rc.closed() {
			t.Errorf("Serial %d accepted", serial)
		}
	}
}

// The client asks for file descriptors, then cancels. The proxy agreed with the bus already, so only the proxy stands
// between fds and a client that has none.
const cancelledFDs = "\x00AUTH EXTERNAL %s\r\nNEGOTIATE_UNIX_FD\r\nCANCEL\r\nAUTH EXTERNAL %s\r\nBEGIN\r\n"

func rawWithoutFDs(t *testing.T, addr string) *rawClient {
	uid := hexUID(os.Getuid())
	return rawConnectWith(t, addr, strings.ReplaceAll(cancelledFDs, "%s", uid))
}

func TestUnnegotiatedFDs(t *testing.T) {
	bus := startBus(t)
	addr := startProxy(t, bus)
	rc := rawWithoutFDs(t, addr)
	rc.sendFDs(2, busCall("GetId"), 1)
	if !rc.closed() {
		t.Error("File descriptors from a client that didn't negotiate them passed")
	}

	rc = rawWithoutFDs(t, addr)
	peer := connect(t, bus)
	r, w, _ := os.Pipe()
	defer r.Close()
	defer w.Close()
	sig := &dbus.Message{Type: dbus.TypeSignal, Headers: map[dbus.HeaderField]dbus.Variant{
		dbus.FieldDestination: dbus.MakeVariant(rc.name),
		dbus.FieldPath:        dbus.MakeVariant(dbus.ObjectPath("/x")),
		dbus.FieldInterface:   dbus.MakeVariant(svcIface),
		dbus.FieldMember:      dbus.MakeVariant("WithFD"),
	}, Body: []any{dbus.UnixFD(r.Fd())}}
	sig.Headers[dbus.FieldSignature] = dbus.MakeVariant(dbus.SignatureOf(dbus.UnixFD(0)))
	if err := peer.Send(sig, nil).Err; err != nil {
		t.Fatal(err)
	}
	time.Sleep(200 * time.Millisecond)
	rc.send(3, busCall("GetId"))
	for {
		m, err := rc.r.ReadMessage()
		if err != nil {
			t.Fatal(err)
		}
		if m.Header(dbus.FieldMember) == "WithFD" || len(m.FDs()) > 0 {
			t.Error("File descriptors reached a client that didn't negotiate them")
		}
		m.CloseFDs()
		if rs, _ := m.ReplySerial(); rs == 3 {
			break
		}
	}
}

func TestBusCallsRefused(t *testing.T) {
	bus := startBus(t)
	noIface := func(member string, args ...any) *dbus.Message {
		m := busCall(member, args...)
		delete(m.Headers, dbus.FieldInterface)
		return m
	}
	direct := connect(t, bus)
	if err := direct.BusObject().Call("AddMatch", 0, "eavesdrop=true").Err; err != nil {
		t.Fatalf("Control: the bus refused an AddMatch without an interface: %v", err)
	}
	rc := rawConnect(t, startProxy(t, bus))
	for i, m := range []*dbus.Message{
		noIface("AddMatch", "eavesdrop=true"),
		noIface("BecomeMonitor", []string{}, uint32(0)),
		busCall("AddMatch", uint32(1)),
	} {
		serial := uint32(10 + i)
		rc.send(serial, m)
		if r := rc.waitReply(serial); r.Header(dbus.FieldErrorName) != errAccessDenied {
			t.Errorf("%s(%v): got %q", m.Headers[dbus.FieldMember], m.Body, r.Header(dbus.FieldErrorName))
		}
	}
	for i, iface := range []string{"org.freedesktop.DBus.Properties", "org.test.Other"} {
		m := busCall("ListNames")
		m.Headers[dbus.FieldInterface] = dbus.MakeVariant(iface)
		rc.send(uint32(20+i), m)
		if r := rc.waitReply(uint32(20 + i)); r.Header(dbus.FieldErrorName) != errAccessDenied {
			t.Errorf("%s.ListNames on the bus: got %q", iface, r.Header(dbus.FieldErrorName))
		}
	}
}

func TestNoDestinationCall(t *testing.T) {
	bus := startBus(t)
	rc := rawConnect(t, startProxy(t, bus))
	m := echoTo("")
	delete(m.Headers, dbus.FieldDestination)
	rc.send(2, m)
	if r := rc.waitReply(2); r.Header(dbus.FieldErrorName) != errAccessDenied || r.Header(dbus.FieldSender) != "" {
		t.Errorf("Got %q from %q", r.Header(dbus.FieldErrorName), r.Header(dbus.FieldSender))
	}
}

func TestCallerVisible(t *testing.T) {
	bus := startBus(t)
	c := connect(t, startProxy(t, bus))
	peer := connect(t, bus)
	if hasOwner(t, c, peer.Names()[0]) {
		t.Fatal("A peer is visible before it called")
	}
	if _, err := call(peer, c.Names()[0], "/", "org.freedesktop.DBus.Peer.Ping"); err != nil {
		t.Fatal(err)
	}
	if !hasOwner(t, c, peer.Names()[0]) {
		t.Error("A peer that called the client isn't visible to it")
	}
}

func TestPeerUID(t *testing.T) {
	bus := startBus(t)
	addr := startProxyWith(t, bus, func(p *Proxy) { p.uid = os.Getuid() + 1 })
	conn := dialRaw(t, addr)
	conn.Write([]byte("\x00AUTH EXTERNAL " + hexUID(os.Getuid()) + "\r\n"))
	if line, err := wire.NewReader(conn, nil).ReadLine(); err == nil {
		t.Errorf("A client of another uid got %q", line)
	}
}

func TestFDsDuringAuth(t *testing.T) {
	bus := startBus(t)
	conn := dialRaw(t, startProxy(t, bus))
	auth := []byte("\x00AUTH EXTERNAL " + hexUID(os.Getuid()) + "\r\n")
	if err := unix.Sendmsg(rawFD(t, conn), auth, unix.UnixRights(int(os.Stdin.Fd())), nil, 0); err != nil {
		t.Fatal(err)
	}
	hello, _ := wire.Encode(busCall("Hello"), 1)
	conn.Write(append([]byte("BEGIN\r\n"), hello...))
	rc := &rawClient{t: t, conn: conn, r: wire.NewReader(conn, nil)}
	if line, err := rc.r.ReadLine(); err != nil || !strings.HasPrefix(line, "OK ") {
		t.Fatalf("SASL: %q %v", line, err)
	}
	if !rc.closed() {
		t.Error("File descriptors during SASL passed")
	}
}

func TestHelloHold(t *testing.T) {
	bus := startBus(t)
	svc := startService(t, bus, "org.test.Svc.Sub")
	conn := dialRaw(t, startProxy(t, bus, policy("org.test.Svc.Sub", "talk")))
	hello, _ := wire.Encode(busCall("Hello"), 1)
	echo, _ := wire.Encode(echoTo(svc.Names()[0]), 2)
	conn.Write([]byte("\x00AUTH EXTERNAL " + hexUID(os.Getuid()) + "\r\nBEGIN\r\n"))
	conn.Write(append(hello, echo...))
	rc := &rawClient{t: t, conn: conn, r: wire.NewReader(conn, nil)}
	rc.r.ReadLine()
	if r := rc.waitReply(2); r.Type != dbus.TypeMethodReply {
		t.Errorf("Call to the name's owner right after Hello: %q", r.Header(dbus.FieldErrorName))
	}
}
