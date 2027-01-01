package main

import (
	"encoding/json"
	"errors"
	"time"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/wire"
)

type ticket struct {
	ID         string          `json:"id"`
	Capability string          `json:"capability"`
	Params     json.RawMessage `json:"params"`
	Reason     string          `json:"reason"`
	Lease      string          `json:"lease"`
	Scope      string          `json:"scope,omitempty"`
	Summary    string          `json:"summary"`
	Expires    time.Time       `json:"expires"`

	ready     chan struct{}
	done      chan struct{}
	result    response
	attempted bool
}

func (b *broker) grantResponse(p peer, req wire.Request, t *ticket) response {
	g, err := b.requestGrant(p, req, t)
	if err != nil {
		b.logRefusal(req, err)
		return response{Error: err.Error(), Refused: refusalOf(err)}
	}
	res := response{Grant: b.view(g)}
	if c := b.caps[req.Capability]; res.Grant != nil && c.grantor != nil {
		res.Grant.Socket = b.ridingAddr(c, res.Grant.Params)
	}
	return res
}

func (b *broker) startRequest(p peer, req wire.Request) response {
	if !req.Async || !b.totpReady() {
		return b.grantResponse(p, req, nil)
	}
	// The first connection returns as soon as the prompt is pending. The broker owns it from there.
	p.hungUp = nil
	t := &ticket{ready: make(chan struct{}), done: make(chan struct{})}
	go func() {
		t.result = b.grantResponse(p, req, t)
		close(t.done)
	}()
	select {
	case <-t.ready:
		return response{Ticket: t}
	case <-t.done:
		return t.result
	}
}

// Under b.mu, publish the ticket with the same ID as the desktop prompt.
func (b *broker) registerTicket(p *pending, t *ticket, scope string) error {
	if b.tickets == nil {
		b.tickets = make(map[string]*ticket)
	}
	active := 0
	var oldest *ticket
	for _, old := range b.tickets {
		select {
		case <-old.done:
			if oldest == nil || old.Expires.Before(oldest.Expires) {
				oldest = old
			}
		default:
			active++
		}
	}
	if active >= maxAsking {
		return errors.New("Too many pending requests")
	}
	if len(b.tickets) >= maxLog && oldest != nil {
		delete(b.tickets, oldest.ID)
	}
	t.ID, t.Capability, t.Params, t.Reason, t.Lease, t.Summary = p.ID, p.Capability, p.Params, p.Reason, p.Lease, p.Summary
	t.Scope, t.Expires = scope, b.now().Add(wire.AskTimeout)
	b.tickets[p.ID] = t
	return nil
}

func (b *broker) finishRequest(caller peer, req wire.Request) (response, error) {
	b.mu.Lock()
	t := b.tickets[req.Pending]
	p := b.pending[req.Pending]
	if t == nil {
		b.mu.Unlock()
		return response{}, errors.New("Unknown request")
	}
	if req.Op == "approve" {
		if p == nil || t.attempted || !b.now().Before(t.Expires) {
			b.mu.Unlock()
			return response{}, errors.New("Already answered or expired")
		}
		t.attempted = true
	}
	b.mu.Unlock()

	if req.Op == "approve" {
		if err := b.consume(req.Code, t.Expires); err != nil {
			return response{}, err
		}
		if !p.resolve(decision{Allow: true, Lease: p.Lease, How: howTOTP}, nil) {
			return response{}, errors.New("Already answered")
		}
	}
	select {
	case <-caller.hungUp:
		return response{}, errors.New("Stopped waiting")
	case <-t.done:
		if g := t.result.Grant; g != nil {
			b.mu.Lock()
			live := b.grants[g.ID] != nil
			b.mu.Unlock()
			if !live {
				return response{}, errors.New("Grant already ended")
			}
		}
		return t.result, nil
	}
}
