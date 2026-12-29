// Package journal is how the helpers log: the text of slog on stderr. In a journal stream each line starts with the
// <N> priority prefix journald reads, so `journalctl -p warning` finds the warnings
package journal

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"sync"
	"syscall"
)

// No time in a journal stream: journald stamps it
func Setup() {
	slog.SetDefault(slog.New(Handler(os.Stderr, IsStream(os.Stderr))))
}

// A process whose stderr goes elsewhere may inherit $JOURNAL_STREAM, so its device and inode must be those of f
func IsStream(f *os.File) bool {
	var dev, ino uint64
	if _, err := fmt.Sscanf(os.Getenv("JOURNAL_STREAM"), "%d:%d", &dev, &ino); err != nil {
		return false
	}
	fi, err := f.Stat()
	if err != nil {
		return false
	}
	st, ok := fi.Sys().(*syscall.Stat_t)
	return ok && uint64(st.Dev) == dev && uint64(st.Ino) == ino
}

func Handler(w io.Writer, prefixed bool) slog.Handler {
	if !prefixed {
		return slog.NewTextHandler(w, nil)
	}
	mu := &sync.Mutex{}
	noTime := func(groups []string, a slog.Attr) slog.Attr {
		if len(groups) == 0 && a.Key == slog.TimeKey {
			return slog.Attr{}
		}
		return a
	}
	h := prefixHandler{}
	for i, p := range priorities {
		h[i] = slog.NewTextHandler(&prefixWriter{w: w, mu: mu, prefix: p.prefix},
			&slog.HandlerOptions{Level: slog.LevelDebug, ReplaceAttr: noTime})
	}
	return h
}

var priorities = [...]struct {
	level  slog.Level
	prefix string
}{{slog.LevelError, "<3>"}, {slog.LevelWarn, "<4>"}, {slog.LevelInfo, "<6>"}, {slog.LevelDebug, "<7>"}}

type prefixHandler [len(priorities)]slog.Handler

func (h prefixHandler) pick(l slog.Level) slog.Handler {
	for i, p := range priorities {
		if l >= p.level {
			return h[i]
		}
	}
	return h[len(h)-1]
}

func (h prefixHandler) Enabled(_ context.Context, l slog.Level) bool { return l >= slog.LevelInfo }

func (h prefixHandler) Handle(ctx context.Context, r slog.Record) error {
	return h.pick(r.Level).Handle(ctx, r)
}

func (h prefixHandler) WithAttrs(as []slog.Attr) slog.Handler {
	for i := range h {
		h[i] = h[i].WithAttrs(as)
	}
	return h
}

func (h prefixHandler) WithGroup(name string) slog.Handler {
	for i := range h {
		h[i] = h[i].WithGroup(name)
	}
	return h
}

// One write under the lock all priorities share, so lines don't mix
type prefixWriter struct {
	w      io.Writer
	mu     *sync.Mutex
	prefix string
}

func (p *prefixWriter) Write(b []byte) (int, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if _, err := p.w.Write(append([]byte(p.prefix), b...)); err != nil {
		return 0, err
	}
	return len(b), nil
}

func Wrap(systemdCat, namespace, identifier string, argv ...string) []string {
	if systemdCat == "" || namespace == "" {
		return argv
	}
	return append([]string{systemdCat, "--namespace=" + namespace, "--identifier=" + identifier, "--"}, argv...)
}

// Each write to w goes whole, under a lock, so the lines of several writers don't mix. end closes w and waits for
// systemd-cat
func Cat(systemdCat, namespace, identifier string) (w io.Writer, end func(), err error) {
	cmd := exec.Command(systemdCat, "--namespace="+namespace, "--identifier="+identifier)
	in, err := cmd.StdinPipe()
	if err == nil {
		err = cmd.Start()
	}
	if err != nil {
		return nil, nil, fmt.Errorf("Starting systemd-cat: %w", err)
	}
	return &lockedWriter{w: in}, func() {
		in.Close()
		cmd.Wait()
	}, nil
}

type lockedWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func (l *lockedWriter) Write(b []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.w.Write(b)
}
