package main

import (
	"encoding/json"
	"fmt"
	"log/slog"
)

type standingConfig struct {
	Capability string          `json:"capability"`
	Params     json.RawMessage `json:"params"`
}

type standingGrant struct {
	Capability string          `json:"capability"`
	Params     json.RawMessage `json:"params"`
	Summary    string          `json:"summary"`
	Grant      string          `json:"grant,omitempty"`
	Ended      bool            `json:"ended,omitempty"` // under broker.mu
	cap        *capability
}

func checkStanding(grants []standingConfig, caps map[string]*capability) ([]*standingGrant, error) {
	var out []*standingGrant
	for _, s := range grants {
		c, ok := caps[s.Capability]
		if !ok {
			return nil, fmt.Errorf("Standing grant of %s: no such capability", s.Capability)
		}
		if c.grantor != nil {
			return nil, fmt.Errorf("Standing grant of %s: it comes with grants of %s, make that one standing",
				s.Capability, c.GrantedBy)
		}
		if c.Type == "attach" {
			return nil, fmt.Errorf("Standing grant of %s: folders get none, bind what should always be there",
				s.Capability)
		}
		params, err := c.validate(s.Params)
		if err != nil {
			return nil, fmt.Errorf("Standing grant of %s: %w", s.Capability, err)
		}
		for _, o := range out {
			if o.cap == c && string(o.Params) == string(params) {
				return nil, fmt.Errorf("Standing grant of %s %s: listed twice", s.Capability, params)
			}
		}
		out = append(out, &standingGrant{Capability: c.id(), Params: params, Summary: c.describe(params), cap: c})
	}
	return out, nil
}

func (b *broker) grantStanding() {
	for _, s := range b.standing {
		if err := s.cap.inList(s.Params); err != nil {
			slog.Warn("Standing grant", "capability", s.Capability, "err", err)
			continue
		}
		s.cap.covered.Lock()
		if b.matching(s.cap, s.Params) == nil {
			if _, err := b.grant(s.cap, s.Params, s.Summary, "", "standing"); err != nil {
				slog.Warn("Standing grant", "capability", s.Capability, "err", err)
			}
		}
		s.cap.covered.Unlock()
	}
}

func (b *broker) isStanding(c *capability, params json.RawMessage) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	for _, s := range b.standing {
		if s.cap == c && string(s.Params) == string(params) && !s.Ended {
			return true
		}
	}
	return false
}

func (b *broker) endStanding(g *grant) {
	if g.Lease != "standing" {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	for _, s := range b.standing {
		if s.cap == g.cap && string(s.Params) == string(g.Params) {
			s.Ended = true
		}
	}
}

func (b *broker) standingViews() []standingGrant {
	b.mu.Lock()
	defer b.mu.Unlock()
	views := make([]standingGrant, len(b.standing))
	for i, s := range b.standing {
		views[i] = *s
		for _, g := range b.grants {
			if g.cap == s.cap && g.Lease == "standing" && string(g.Params) == string(s.Params) {
				views[i].Grant = g.ID
			}
		}
	}
	return views
}
