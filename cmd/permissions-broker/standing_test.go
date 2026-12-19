package main

import (
	"encoding/json"
	"os"
	"strings"
	"sync"
	"testing"
)

func standingBroker(t *testing.T, c *capability, grants ...string) (*broker, *fakeAsker) {
	t.Helper()
	b, f := testBroker(t)
	b.caps[c.id()] = c
	for _, p := range grants {
		b.cfg.Grants = append(b.cfg.Grants, standingConfig{Capability: c.id(), Params: json.RawMessage(p)})
	}
	again, err := newBroker(b.cfg, b.caps, b.sb, f.ask)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { again.endAll("test over") })
	return again, f
}

func TestStandingConfig(t *testing.T) {
	cmd, attach := testCap(t, "command"), folders(t, `{"path": "/srv"}`)
	caps := map[string]*capability{cmd.id(): cmd, attach.id(): attach}
	for _, tc := range []struct {
		grants []standingConfig
		want   string
	}{
		{[]standingConfig{{Capability: "none"}}, "no such capability"},
		{[]standingConfig{{Capability: attach.id(), Params: json.RawMessage(`{"path": "/srv"}`)}}, "folders"},
		{[]standingConfig{{Capability: cmd.id(), Params: json.RawMessage(`{"unit": "x"}`)}}, "takes no parameter"},
		{[]standingConfig{{Capability: cmd.id(), Params: json.RawMessage(`{"path": "/a"}`)},
			{Capability: cmd.id(), Params: json.RawMessage(`{ "path":"/a" }`)}}, "twice"},
	} {
		if _, err := checkStanding(tc.grants, caps); err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("Standing grants %+v: %v, want %q", tc.grants, err, tc.want)
		}
	}
	if s, err := checkStanding([]standingConfig{{Capability: cmd.id(), Params: json.RawMessage(`{}`)}}, caps); err != nil ||
		len(s) != 1 {
		t.Errorf("A valid standing grant: %v", err)
	}
}

// P12
func TestStandingAtStart(t *testing.T) {
	c := testCap(t, "command")
	instancesIn(t, c, "a")
	b, f := standingBroker(t, c, `{"path": "a"}`, `{"path": "b"}`)
	b.grantStanding()
	gs := b.liveGrants()
	if len(gs) != 1 || string(gs[0].Params) != `{"path":"a"}` || gs[0].Lease != "standing" || f.count() != 0 {
		t.Fatalf("Standing grants at start: %+v, asked %d times", gs, f.count())
	}
	if v := b.standingViews(); len(v) != 2 || v[0].Grant != gs[0].ID || v[1].Grant != "" {
		t.Errorf("The window's standing grants: %+v", v)
	}
}

// P1
func TestStandingRevoke(t *testing.T) {
	c := testCap(t, "command")
	b, f := standingBroker(t, c, `{"path": "/a"}`)
	b.grantStanding()
	res, err := callRun(b, peerAt(t, os.Getpid()), `{"path": "/a"}`, "")
	if err != nil || f.count() != 0 || res.Grant.Lease != "standing" || calledWith(t, res).Validity != "PT28800S" {
		t.Fatalf("The standing grant: %+v, %v, asked %d times", res, err, f.count())
	}
	g := res.Grant
	if _, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "/b"}`, "PT1H")); err == nil || f.count() != 1 {
		t.Errorf("Other parameters: %v, asked %d times", err, f.count())
	}
	if _, err := b.revoke(g.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "/a"}`, "PT1H")); err == nil || f.count() != 2 {
		t.Errorf("A revoked standing grant came back: %v, asked %d times", err, f.count())
	}
	if v := b.standingViews(); !v[0].Ended || v[0].Grant != "" {
		t.Errorf("The window's standing grant: %+v", v)
	}
	again, err := newBroker(b.cfg, b.caps, b.sb, f.ask)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { again.endAll("test over") })
	again.grantStanding()
	if gs := again.liveGrants(); len(gs) != 1 || gs[0].Lease != "standing" {
		t.Errorf("Started again: %+v", gs)
	}
}

// P1
func TestStandingRelease(t *testing.T) {
	c := testCap(t, "command")
	b, f := standingBroker(t, c, `{"path": "/a"}`)
	b.grantStanding()
	g := b.liveGrants()[0]
	if err := b.release(g.ID, "released from inside"); err != nil {
		t.Fatal(err)
	}
	if _, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"path": "/a"}`, "PT1H")); err == nil || f.count() != 1 {
		t.Errorf("A released standing grant came back: %v, asked %d times", err, f.count())
	}
}

// No grantStanding: as when the instance wasn't there at start
func TestStandingConcurrent(t *testing.T) {
	c := testCap(t, "command")
	b, f := standingBroker(t, c, `{}`)
	var wg sync.WaitGroup
	for range 20 {
		wg.Go(func() { _, _ = b.request(peerAt(t, os.Getpid()), req(c.id(), `{}`, "PT1H")) })
	}
	wg.Wait()
	if n := len(b.liveGrants()); n != 1 || f.count() != 0 {
		t.Errorf("%d grants made for one standing grant, asked %d times", n, f.count())
	}
	if len(b.log) != 0 {
		t.Errorf("Standing grants logged: %d", len(b.log))
	}
}
