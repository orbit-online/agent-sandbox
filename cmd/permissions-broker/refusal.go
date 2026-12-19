package main

import (
	"errors"
	"fmt"
	"log/slog"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/wire"
)

// The refused table of docs/permissions.md (Requests). Clients and tests go by the category, never by the message
type refusal string

const (
	refUnknown    refusal = "unknown"
	refParams     refusal = "params"
	refArguments  refusal = "arguments"
	refReason     refusal = "reason"
	refLease      refusal = "lease"
	refUnshared   refusal = "unshared"
	refCeiling    refusal = "ceiling"
	refInstance   refusal = "instance"
	refHeld       refusal = "held"
	refAsking     refusal = "asking"
	refBlocked    refusal = "blocked"
	refDenied     refusal = "denied"
	refUnanswered refusal = "unanswered"
	refFailed     refusal = "failed"
	refNoGrant    refusal = "nogrant"
	refGone       refusal = "gone"
)

type refusedError struct {
	why refusal
	err error
}

func (e *refusedError) Error() string { return e.err.Error() }
func (e *refusedError) Unwrap() error { return e.err }

func refuse(why refusal, err error) error {
	if err == nil {
		return nil
	}
	var r *refusedError
	if errors.As(err, &r) {
		return err
	}
	return &refusedError{why: why, err: err}
}

func refusef(why refusal, format string, args ...any) error {
	return &refusedError{why: why, err: fmt.Errorf(format, args...)}
}

func refusalOf(err error) refusal {
	var r *refusedError
	if errors.As(err, &r) {
		return r.why
	}
	return ""
}

// Refusals whose message is in the words of the broker alone: the others may repeat what the sandbox sent, which
// stays out of the journal
var ownWords = map[refusal]bool{refAsking: true, refBlocked: true, refDenied: true, refUnanswered: true, refGone: true,
	refFailed: true, refUnshared: true, refHeld: true, refNoGrant: true}

func (b *broker) logRefusal(req wire.Request, err error) {
	why := refusalOf(err)
	attrs := []any{"op", req.Op, "refused", string(why)}
	if c, ok := b.caps[req.Capability]; ok {
		attrs = append(attrs, "capability", c.id())
		if _, ok := c.Commands[req.Command]; ok {
			attrs = append(attrs, "command", req.Command)
		}
	}
	if ownWords[why] {
		attrs = append(attrs, "err", err.Error())
	}
	slog.Info("Refused", attrs...)
}
