package main

import (
	"encoding/json"
	"log/slog"
)

const (
	howTOTP    = "totp"
	howButton  = "button" // Allow or Deny on the notification
	howBody    = "body"
	howForeign = "foreign" // an action key that isn't ours: the button of a replacement
	howWindow  = "window"
	howClosed  = "closed"
	howTimeout = "timeout"
	howGone    = "gone"
)

type decision struct {
	Allow  bool
	Lease  string
	Params json.RawMessage
	How    string
}

func logAnswer(p *pending, options bool, d decision, err error) {
	attrs := []any{"pending", p.ID, "capability", p.Capability}
	switch {
	case err != nil:
		slog.Warn("Asking failed", append(attrs, "err", err)...)
	case d.How == howTimeout:
		waited := "notification"
		if options {
			waited = "window"
		}
		slog.Info("Timed out", append(attrs, "waiting", waited)...)
	case d.How == howGone:
		slog.Info("Caller stopped waiting", attrs...)
	case d.How == howClosed:
		slog.Info("Closed unanswered", attrs...)
	default:
		attrs = append(attrs, "allow", d.Allow, "via", d.How)
		if d.Allow {
			attrs = append(attrs, "lease", d.Lease, "narrowed", len(d.Params) > 0)
		}
		slog.Info("Answered", attrs...)
	}
}
