package main

import (
	"fmt"
	"net"
	"sync"
	"time"
)

// Several lines of LineMax (48 KiB, journald.conf(5)) and far more than the app prints before the journald of the
// sandbox listens, at little cost next to the app
const bufMax = 256 << 10

const dialRetry = 100 * time.Millisecond

// stream copies what it's given to a stdout stream of journald. Write never waits for journald: what it hasn't taken
// waits here, up to bufMax, and what doesn't fit is left out
type stream struct {
	path, ident string

	mu      sync.Mutex
	buf     []byte
	sending int // taken by run, not yet written
	lost    int
	midLine bool
	off     bool

	wake chan struct{}
	quit chan struct{}
	once sync.Once
	done chan struct{}
}

func newStream(path, ident string) *stream {
	return &stream{path: path, ident: ident, wake: make(chan struct{}, 1), quit: make(chan struct{}),
		done: make(chan struct{})}
}

func (j *stream) Write(p []byte) (int, error) {
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.off || len(p) == 0 {
		return len(p), nil
	}
	var note string
	if j.lost > 0 {
		// The level prefix of the stream
		note = fmt.Sprintf("<4>app-log: %d bytes of output left out here: more than %d KiB waited for the journal\n",
			j.lost, bufMax>>10)
		if j.midLine {
			note = "\n" + note
		}
	}
	if len(j.buf)+j.sending+len(note)+len(p) > bufMax {
		j.lost += len(p)
		return len(p), nil
	}
	j.buf = append(append(j.buf, note...), p...)
	j.lost = 0
	j.midLine = p[len(p)-1] != '\n'
	select {
	case j.wake <- struct{}{}:
	default:
	}
	return len(p), nil
}

// No journal: what waits is dropped and nothing more is kept
func (j *stream) stop() {
	j.mu.Lock()
	j.off, j.buf = true, nil
	j.mu.Unlock()
	j.once.Do(func() { close(j.quit) })
}

// Hands journald what waits, for at most d
func (j *stream) end(d time.Duration) {
	j.once.Do(func() { close(j.quit) })
	select {
	case <-j.done:
	case <-time.After(d):
	}
}

// Connects at the first line and whenever the stream broke, retrying until the socket is there, and once more when
// ended
func (j *stream) run() {
	defer close(j.done)
	var conn net.Conn
	defer func() {
		if conn != nil {
			conn.Close()
		}
	}()
	for p := j.next(); p != nil; p = j.next() {
		for len(p) > 0 {
			if conn == nil {
				c, err := j.dial()
				if err != nil {
					select {
					case <-j.quit:
						return
					default:
					}
					select {
					case <-time.After(dialRetry):
					case <-j.quit:
					}
					continue
				}
				conn = c
			}
			n, err := conn.Write(p)
			p = p[n:]
			if err != nil {
				conn.Close()
				conn = nil
			}
		}
	}
}

func (j *stream) next() []byte {
	for {
		j.mu.Lock()
		p := j.buf
		j.buf, j.sending = nil, len(p)
		j.mu.Unlock()
		if len(p) > 0 {
			return p
		}
		select {
		case <-j.wake:
		case <-j.quit:
			return nil
		}
	}
}

func (j *stream) dial() (net.Conn, error) {
	c, err := net.Dial("unix", j.path)
	if err != nil {
		return nil, err
	}
	// The header of sd_journal_stream_fd: identifier, no unit, priority info, level prefixes, no forwarding
	if _, err := fmt.Fprintf(c, "%s\n\n6\n1\n0\n0\n0\n", j.ident); err != nil {
		c.Close()
		return nil, err
	}
	return c, nil
}
