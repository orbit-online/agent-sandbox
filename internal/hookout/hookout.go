// Package hookout is what the splash shows of a hook that failed: its name, why, and the last lines of its output,
// which still goes to the journal whole
package hookout

import (
	"bytes"
	"io"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
)

const (
	MaxLines = 20
	MaxBytes = 4 << 10
)

// Tail passes what is written on to w and keeps the last MaxBytes of it
type Tail struct {
	w   io.Writer
	mu  sync.Mutex
	buf []byte
	cut bool
}

func NewTail(w io.Writer) *Tail { return &Tail{w: w} }

// An error of w doesn't fail the hook, whose output only goes to the journal
func (t *Tail) Write(p []byte) (int, error) {
	t.mu.Lock()
	t.buf = append(t.buf, p...)
	if len(t.buf) > MaxBytes {
		t.buf = append(t.buf[:0], t.buf[len(t.buf)-MaxBytes:]...)
		t.cut = true
	}
	t.mu.Unlock()
	t.w.Write(p)
	return len(p), nil
}

// Lines leaves out a line cut by MaxBytes
func (t *Tail) Lines() string {
	t.mu.Lock()
	defer t.mu.Unlock()
	b := bytes.TrimRight(t.buf, " \t\r\n")
	if t.cut {
		if i := bytes.IndexByte(b, '\n'); i >= 0 {
			b = b[i+1:]
		} else {
			b = nil
		}
	}
	lines := strings.Split(string(b), "\n")
	if len(lines) > MaxLines {
		lines = lines[len(lines)-MaxLines:]
	}
	return strings.Join(lines, "\n")
}

var storeHash = regexp.MustCompile(`^[0-9a-df-np-sv-z]{32}-`)

// /nix/store/<hash>-mesh-up and /nix/store/<hash>-mesh/bin/mesh-up are both mesh-up
func Name(path string) string {
	return storeHash.ReplaceAllString(filepath.Base(path), "")
}

func Report(path string, err error, t *Tail) string {
	r := Name(path) + ": " + err.Error()
	if out := t.Lines(); out != "" {
		r += "\n" + out
	}
	return r
}
