package main

import (
	"context"
	"encoding/json"
	"time"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/notify"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/wire"
	"pgregory.net/rapid"
)

func (mc *machine) drawPending(t *rapid.T, notification bool) *refPending {
	var ps []*refPending
	for _, p := range mc.m.pending {
		if !notification || !p.options {
			ps = append(ps, p)
		}
	}
	if len(ps) == 0 {
		t.Skip("Nothing pending")
	}
	p := ps[rapid.IntRange(0, len(ps)-1).Draw(t, "pending")]
	t.Logf("Pending %s: %s %s for %s", p.tag, p.cap, p.params, p.lease)
	return p
}

func (mc *machine) NotifyAllow(t *rapid.T) {
	p := mc.drawPending(t, true)
	before := mc.grantedCount()
	p.call.answer <- "allow"
	mc.allowed(t, p, "", nil, mc.waitDone(t, p), before)
}

func (mc *machine) NotifyDeny(t *rapid.T) {
	p := mc.drawPending(t, true)
	p.call.answer <- "deny"
	mc.refused(t, p, mc.waitDone(t, p), refDenied)
}

func (mc *machine) NotifyOptions(t *rapid.T) {
	p := mc.drawPending(t, true)
	timers := mc.clk.asked(wire.OptionsTimeout)
	p.call.answer <- "options"
	for deadline := time.Now().Add(settle); mc.clk.asked(wire.OptionsTimeout) == timers; {
		if time.Now().After(deadline) {
			mc.fatalf(t, "Options on %s: the window's wait didn't start", p.tag)
		}
		time.Sleep(time.Millisecond)
	}
	p.options, p.optionsAt = true, mc.m.now
}

// The parameters are drawn as a request draws them: the window is the host, but the broker checks its answer again
func (mc *machine) WindowAnswer(t *rapid.T) {
	p := mc.drawPending(t, false)
	ans := wire.Request{Op: "answer", Pending: p.id, Allow: rapid.Bool().Draw(t, "allow")}
	if ans.Allow {
		ans.Lease = drawLease(t)
		if rapid.Bool().Draw(t, "narrow") {
			h := func(t *rapid.T, arg string) (string, bool) { return mc.hint(t, p.cap, arg) }
			ans.Params = drawObject(t, mc.m.caps[p.cap].params, oracleMaxParam, false, often(t, 7, "valid"), h)
		}
	}
	before := mc.grantedCount()
	if res := mc.b.handleControl(nil, mc.w.host, ans); res.Error != "" {
		mc.fatalf(t, "Answer to %s: %s", p.tag, res.Error)
	}
	res := mc.waitDone(t, p)
	if !ans.Allow {
		mc.refused(t, p, res, refDenied)
		return
	}
	mc.allowed(t, p, ans.Lease, ans.Params, res, before)
}

func (mc *machine) refused(t *rapid.T, p *refPending, res response, want refusal) {
	mc.m.dropPending(p)
	mc.m.closeGate(p, false)
	if res.Refused != want {
		mc.fatalf(t, "Request %s %s on a refusal: %+v", p.cap, p.params, res)
	}
}

// P3, P9
func (mc *machine) allowed(t *rapid.T, p *refPending, lease string, params json.RawMessage, res response, before int) {
	m := mc.m
	v := m.answered(p, lease, params)
	m.dropPending(p)
	m.closeGate(p, true)
	made := mc.grantedSince(before)
	if v.refused() {
		if !refusedAs(res, v) || len(made) > 0 {
			mc.fatalf(t, "Allowed %s %s %q %s: %q (%s), grants %v; want refused as one of %v", p.cap, p.params, lease,
				params, res.Error, res.Refused, made, v.broken)
		}
		return
	}
	m.consented[storeKey{p.cap, v.params}] = true
	if v.kind == "live" {
		mc.delivered(t, v.grant, res, p.isCall, p.args)
		return
	}
	if len(made) != 1 {
		mc.fatalf(t, "Allowed %s %s %s made grants %v: %s", p.cap, v.params, v.lease, made, res.Error)
	}
	g, _ := m.grant(made[0], p.cap, v.params, v.lease)
	mc.delivered(t, g, res, p.isCall, p.args)
	if v.lease == "once" {
		mc.waitEnded(t, m.endWhere(func(o *refGrant) bool { return o == g })...)
	}
}

type askCall struct {
	p      notify.Prompt
	answer chan string
}

type notifier struct{ calls chan *askCall }

func (n *notifier) ask(ctx context.Context, p notify.Prompt) (string, error) {
	c := &askCall{p: p, answer: make(chan string, 1)}
	select {
	case n.calls <- c:
	case <-ctx.Done():
		return "", nil
	}
	select {
	case a := <-c.answer:
		return a, nil
	case <-ctx.Done():
		// Taken down or not answered: no action and no error, as from the notification server
		return "", nil
	}
}
