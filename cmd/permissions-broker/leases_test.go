package main

import (
	"context"
	"encoding/json"
	"os"
	"testing"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/notify"
)

func TestDurationLease(t *testing.T) {
	b, _ := testBroker(t, "allow")
	c := testCap(t, "command")
	b.caps[c.id()] = c
	g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{}`, "PT1S"))
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-g.ended:
	case <-time.After(3 * time.Second):
		t.Error("A one-second lease didn't end")
	}
}

func TestLockLease(t *testing.T) {
	b, _ := testBroker(t, "allow")
	c := testCap(t, "command")
	b.caps[c.id()] = c
	if _, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{}`, "lock")); err == nil {
		t.Error("Lock lease granted without the screen lock watched")
	}
	b.lockOK = true
	g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{}`, "lock"))
	if err != nil {
		t.Fatal(err)
	}
	b.lockEvent("test lock")
	select {
	case <-g.ended:
	case <-time.After(time.Second):
		t.Error("The lock didn't end the lease")
	}
}

func TestRanOut(t *testing.T) {
	b, _ := testBroker(t, "allow")
	clk := newFakeClock()
	b.clock = clk
	c := testCap(t, "command")
	b.caps[c.id()] = c
	if _, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{}`, "PT1H")); err != nil {
		t.Fatal(err)
	}
	// The lease is over but its timer hasn't fired
	clk.jump(2 * time.Hour)
	if res, err := callRun(b, peerAt(t, os.Getpid()), `{}`, "PT1H"); err == nil {
		t.Errorf("Ran with %q after the lease ran out", res.Output)
	}
}

// P4
func TestNoOutputAfterEnd(t *testing.T) {
	b, _ := testBroker(t, "allow")
	c := testCap(t, "command")
	b.caps[c.id()] = c
	g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{}`, "PT1H"))
	if err != nil {
		t.Fatal(err)
	}
	for range cap(callSlots) {
		callSlots <- struct{}{}
	}
	type result struct {
		cred string
		err  error
	}
	done := make(chan result, 1)
	go func() {
		res, err := callRun(b, peerAt(t, os.Getpid()), `{}`, "PT1H")
		done <- result{res.Output, err}
	}()
	waitSlotTaken(t, c)
	if _, err := b.revoke(g.ID); err != nil {
		t.Fatal(err)
	}
	for range cap(callSlots) {
		<-callSlots
	}
	if r := <-done; r.err == nil || r.cred != "" {
		t.Errorf("Issued %q for a grant revoked while waiting for a call slot", r.cred)
	}
}

// P9: the sleep stands for a slow bus
func TestLockWatchedOnReturn(t *testing.T) {
	b, _ := testBroker(t, "allow")
	c := testCap(t, "command")
	b.caps[c.id()] = c
	signals := make(chan *dbus.Signal)
	watchLogind(b, func() (<-chan *dbus.Signal, string, error) {
		time.Sleep(100 * time.Millisecond)
		return signals, "1", nil
	})
	if _, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{}`, "lock")); err != nil {
		t.Fatalf("Lock lease refused right after watchLogind: %v", err)
	}
	close(signals)
	for deadline := time.Now().Add(3 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		b.mu.Lock()
		ok := b.lockOK
		b.mu.Unlock()
		if !ok {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("Lock still watched after the signals ended")
		}
	}
}

// P9
func TestLockLostWhileAsking(t *testing.T) {
	b, _ := testBroker(t)
	b.lockOK = true
	b.ask = func(context.Context, notify.Prompt) (string, error) {
		b.mu.Lock()
		b.lockOK = false
		b.mu.Unlock()
		b.lockEvent("lost the system bus")
		return "allow", nil
	}
	c := testCap(t, "command")
	b.caps[c.id()] = c
	if g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{}`, "lock")); err == nil {
		t.Errorf("Granted a lock lease nothing watches: %+v", g)
	}
	if gs := b.liveGrants(); len(gs) != 0 {
		t.Errorf("Live: %+v", gs)
	}
	if g, err := b.grant(c, json.RawMessage(`{}`), "x", "", "lock"); err == nil {
		t.Errorf("grant made a lock lease nothing watches: %+v", g)
	}
}

// P9: globbed locks the screen while the grant is being made live
func TestLockWhileGranting(t *testing.T) {
	b, _ := testBroker(t, "allow")
	b.lockOK = true
	c := testSocket(t, b, "a")
	b.syncSockets(c)
	globbed = func() { b.lockEvent("the screen locked") }
	t.Cleanup(func() { globbed = func() {} })
	g, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"vm": "a"}`, "lock"))
	if err == nil || refusalOf(err) != refLease {
		t.Errorf("A lock lease granted across a screen lock: %+v, %v", g, err)
	}
	if gs := b.liveGrants(); len(gs) != 0 {
		t.Errorf("Live after the screen locked: %+v", gs)
	}
}
