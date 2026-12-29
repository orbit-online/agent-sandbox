package main

import (
	"errors"
	"fmt"
	"slices"
	"time"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mounts"
	"github.com/orbit-online/agent-sandbox/internal/proc"
)

const maxHeld = 20

type held struct {
	Grant   string          `json:"grant"`
	Summary string          `json:"summary"`
	Why     string          `json:"why"`
	Time    time.Time       `json:"time"`
	Holders []mounts.Holder `json:"holders"`
}

func (b *broker) recordHeld(g *grant, why string) {
	if len(g.Holders) == 0 {
		return
	}
	b.mu.Lock()
	b.heldGrants = append(b.heldGrants, held{Grant: g.ID, Summary: g.Summary, Why: why, Time: b.now(), Holders: g.Holders})
	if n := len(b.heldGrants); n > maxHeld {
		b.heldGrants = b.heldGrants[n-maxHeld:]
	}
	b.mu.Unlock()
	b.event("held", g.ID)
}

func (b *broker) heldViews() []held {
	b.mu.Lock()
	all := slices.Clone(b.heldGrants)
	b.mu.Unlock()
	var out []held
	for _, h := range all {
		h.Holders = slices.DeleteFunc(slices.Clone(h.Holders), func(p mounts.Holder) bool {
			start, ok := mounts.StartTime(p.Pid)
			return !ok || start != p.Start
		})
		if len(h.Holders) > 0 {
			out = append(out, h)
		}
	}
	return out
}

func (b *broker) endHeld(grant string) error {
	b.mu.Lock()
	i := slices.IndexFunc(b.heldGrants, func(h held) bool { return h.Grant == grant })
	if i < 0 {
		b.mu.Unlock()
		return fmt.Errorf("Nothing recorded as holding %q", grant)
	}
	hs := b.heldGrants[i].Holders
	b.heldGrants = slices.Delete(b.heldGrants, i, i+1)
	b.mu.Unlock()
	return b.endHolders(hs)
}

// Through a pidfd taken before the start time and the sandbox are checked, so a pid since reused isn't signalled
func (b *broker) endHolders(hs []mounts.Holder) error {
	var errs []error
	for _, h := range hs {
		fd, err := unix.PidfdOpen(h.Pid, 0)
		if err != nil {
			continue
		}
		start, ok := mounts.StartTime(h.Pid)
		switch {
		case !ok || start != h.Start || !proc.Alive(fd):
			// another process by now, or gone
		case !b.sb.contains(h.Pid) || !proc.Alive(fd):
			errs = append(errs, fmt.Errorf("%d isn't in the sandbox", h.Pid))
		default:
			if err := unix.PidfdSendSignal(fd, unix.SIGKILL, nil, 0); err != nil && !errors.Is(err, unix.ESRCH) {
				errs = append(errs, fmt.Errorf("Ending %d: %w", h.Pid, err))
			}
		}
		unix.Close(fd)
	}
	return errors.Join(errs...)
}
