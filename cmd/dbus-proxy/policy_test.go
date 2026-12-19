package main

import (
	"strings"
	"testing"

	"github.com/godbus/dbus/v5"
)

func TestHidden(t *testing.T) {
	bus := startBus(t)
	svc := startService(t, bus)
	c := connect(t, startProxy(t, bus))
	if hasOwner(t, c, svcName) {
		t.Error("NameHasOwner true for a hidden name")
	}
	if strings.Contains(listNames(t, c), " "+svcName+" ") {
		t.Error("ListNames lists a hidden name")
	}
	_, err := call(c, svcName, "/org/test", svcIface+".Echo", "x")
	wantErr(t, "call to a hidden name", err, errServiceUnknown)
	_, err = call(c, svc.Names()[0], "/org/test", svcIface+".Echo", "x")
	wantErr(t, "call to a hidden unique name", err, errNameHasNoOwner)
	err = busCallOn(c, "GetNameOwner", svcName)
	wantErr(t, "GetNameOwner of a hidden name", err, errNameHasNoOwner)
}

func TestSee(t *testing.T) {
	bus := startBus(t)
	startService(t, bus)
	c := connect(t, startProxy(t, bus, policy(svcName, "see")))
	if !hasOwner(t, c, svcName) {
		t.Error("NameHasOwner false for a name the client may see")
	}
	if !strings.Contains(listNames(t, c), " "+svcName+" ") {
		t.Error("ListNames doesn't list a name the client may see")
	}
	if err := busCallOn(c, "GetNameOwner", svcName); err != nil {
		t.Errorf("GetNameOwner: %v", err)
	}
	_, err := call(c, svcName, "/org/test", svcIface+".Echo", "x")
	wantErr(t, "call to a seen name", err, errAccessDenied)
}

func TestTalk(t *testing.T) {
	bus := startBus(t)
	svc := startService(t, bus)
	c := connect(t, startProxy(t, bus, policy(svcName, "talk")))
	var s string
	for _, dest := range []string{svcName, svc.Names()[0]} {
		for _, p := range []dbus.ObjectPath{"/org/test", "/other"} {
			r, err := call(c, dest, p, svcIface+".Echo", "hi")
			if err != nil {
				t.Fatalf("Call %s %s: %v", dest, p, err)
			}
			if r.Store(&s); s != "hi" {
				t.Errorf("Reply %q", s)
			}
		}
	}
	err := busCallOn(c, "RequestName", svcName+".Mine", uint32(0))
	wantErr(t, "RequestName without own", err, errServiceUnknown)
}

func TestOwn(t *testing.T) {
	bus := startBus(t)
	c := connect(t, startProxy(t, bus, policy("org.test.Mine", "own"), policy("org.test.Seen", "see")))
	r, err := c.RequestName("org.test.Mine", dbus.NameFlagDoNotQueue)
	if err != nil || r != dbus.RequestNameReplyPrimaryOwner {
		t.Fatalf("RequestName of an owned name: %v %v", r, err)
	}
	_, err = c.RequestName("org.test.Seen", dbus.NameFlagDoNotQueue)
	wantErr(t, "RequestName of a seen name", err, errAccessDenied)
	_, err = c.RequestName("org.test.Other", dbus.NameFlagDoNotQueue)
	wantErr(t, "RequestName of a hidden name", err, errServiceUnknown)
	other := connect(t, bus)
	if _, err := call(other, "org.test.Mine", "/", "org.freedesktop.DBus.Peer.Ping"); err != nil {
		t.Errorf("Ping the owned name from the bus: %v", err)
	}
}
