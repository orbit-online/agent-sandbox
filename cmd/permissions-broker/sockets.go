package main

import (
	"bufio"
	"bytes"
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"slices"
	"time"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mounts"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/wire"
	"github.com/orbit-online/agent-sandbox/internal/proc"
)

func listen(path string) (*net.UnixListener, error) {
	_ = os.Remove(path)
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return nil, fmt.Errorf("Listening on %s: %w", path, err)
	}
	return ln, nil
}

func (b *broker) serveOn(ln *net.UnixListener, handle func(*net.UnixConn, peer, wire.Request) response) {
	acceptLoop(ln, func(conn *net.UnixConn) {
		defer conn.Close()
		p, err := peerOf(conn)
		if err != nil {
			return
		}
		defer unix.Close(p.pidfd)
		_ = conn.SetReadDeadline(time.Now().Add(readTimeout))
		var req wire.Request
		if err := json.NewDecoder(io.LimitReader(conn, maxRequest)).Decode(&req); err != nil {
			_ = json.NewEncoder(conn).Encode(response{Error: "Not a JSON request"})
			return
		}
		_ = conn.SetReadDeadline(time.Time{})
		if p.gone() {
			return
		}
		if req.Op == "watch" {
			b.streamEvents(conn)
			return
		}
		if req.Op == "request" || req.Op == "call" {
			p.hungUp = watchHangUp(conn)
		}
		_ = json.NewEncoder(conn).Encode(handle(conn, p, req))
	})
}

// What is read from /proc/<pid> counts only if the pidfd shows the process alive after the read: the pid could name
// another process by then. hungUp is nil (never closes) but for a request or a call
type peer struct {
	pid, pidfd int
	hungUp     <-chan struct{}
}

// A client sends one request and then only waits, so more counts as a hang-up. Whitespace doesn't: the newline
// json.Encoder ends the request with is still unread when the request ends where the buffer of the decoder did
func watchHangUp(conn *net.UnixConn) <-chan struct{} {
	gone := make(chan struct{})
	go func() {
		defer close(gone)
		var buf [512]byte
		for {
			n, err := conn.Read(buf[:])
			if err != nil || len(bytes.TrimLeft(buf[:n], " \t\r\n")) > 0 {
				return
			}
		}
	}()
	return gone
}

func (p peer) gone() bool { return !proc.Alive(p.pidfd) }

func peerOf(conn *net.UnixConn) (peer, error) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return peer{}, err
	}
	pidfd := -1
	var sockErr error
	if err := raw.Control(func(fd uintptr) {
		pidfd, sockErr = unix.GetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_PEERPIDFD)
	}); err != nil {
		return peer{}, err
	}
	if sockErr != nil {
		return peer{}, sockErr
	}
	pid, err := proc.PidOf(pidfd)
	if err != nil {
		unix.Close(pidfd)
		return peer{}, err
	}
	return peer{pid: pid, pidfd: pidfd}, nil
}

func (b *broker) handleRequest(_ *net.UnixConn, p peer, req wire.Request) response {
	var res response
	var err error
	switch req.Op {
	case "list":
		res.Capabilities = b.listCapabilities()
		res.Grants = b.grantViews()
	case "totp":
		res.TOTP = b.totpReady()
	case "request", "prepare", "approve":
		var t *ticket
		if req.Op != "request" && !b.cfg.TOTP {
			err = errors.New("TOTP approvals disabled")
			break
		}
		switch req.Op {
		case "prepare":
			if !b.totpReady() {
				err = errors.New("TOTP unavailable: check host enrollment")
				break
			}
			t = &ticket{Capability: req.Capability}
		case "approve":
			t, err = b.approve(req.Pending, req.Code)
			if err != nil {
				break
			}
			req = wire.Request{Op: "approve", Capability: t.Capability, Params: t.Params, Reason: t.Reason, Lease: t.Lease}
		}
		if err != nil {
			break
		}
		var g *grant
		g, err = b.requestGrant(p, req, t)
		if req.Op == "prepare" && err == nil && g == nil {
			res.Ticket = t
		}
		res.Grant = b.view(g)
		if c := b.caps[req.Capability]; res.Grant != nil && c.grantor != nil {
			res.Grant.Socket = b.ridingAddr(c, res.Grant.Params)
		}
	case "call":
		res, err = b.call(p, req)
	case "release":
		err = b.release(req.Grant, "released from inside")
	case "status":
		res.Grants = b.grantViews()
	case "share":
		err = b.shareFrom(p)
	default:
		err = fmt.Errorf("Unknown operation %q", req.Op)
	}
	if err != nil {
		res.Error, res.Refused = err.Error(), refusalOf(err)
		b.logRefusal(req, err)
	}
	return res
}

// Anything in the sandbox is in another user namespace, whatever path it reaches the socket by
func (b *broker) handleControl(_ *net.UnixConn, p peer, req wire.Request) response {
	if !proc.SameNs(p.pid, "user") || p.gone() {
		return response{Error: "Only from the host"}
	}
	var res response
	var err error
	switch req.Op {
	case "state":
		b.mu.Lock()
		for _, p := range b.pending {
			res.Pending = append(res.Pending, p)
		}
		// In arrival order, not map order: a refresh mustn't move the row under the user's pointer
		slices.SortFunc(res.Pending, func(x, y *pending) int { return cmp.Compare(x.seq, y.seq) })
		res.Log = slices.Clone(b.log)
		b.mu.Unlock()
		res.Grants = b.grantViews()
		res.Capabilities = b.listCapabilities()
		res.Held = b.heldViews()
		b.mu.Lock()
		res.Calls = slices.Clone(b.calls)
		b.mu.Unlock()
		res.Standing = b.standingViews()
		res.Overview = b.overviewState()
		res.Agent = b.cfg.Agent
	case "options":
		err = b.markOptions(req.Pending)
	case "answer":
		err = b.answer(req)
	case "revoke":
		res.Holders, err = b.revoke(req.Grant)
	case "end":
		var errs []error
		for _, g := range req.Grants {
			errs = append(errs, b.endHeld(g))
		}
		err = errors.Join(errs...)
	default:
		err = fmt.Errorf("Unknown operation %q", req.Op)
	}
	if err != nil {
		res.Error, res.Refused = err.Error(), refusalOf(err)
	}
	return res
}

func (b *broker) shareFrom(p peer) error {
	if b.sb.mnt == nil || !sameFile(b.sb.mnt, fmt.Sprintf("/proc/%d/ns/mnt", p.pid)) || p.gone() {
		return errors.New("Only from the sandbox's outer mount namespace")
	}
	b.mu.Lock()
	if b.shareAsked {
		b.mu.Unlock()
		return errors.New("Asked to share once already")
	}
	b.shareAsked = true
	b.mu.Unlock()
	if copied, err := b.sb.copied(); err != nil || copied {
		return errors.New("Too late to share: the sandbox's mount namespace was copied already")
	}
	dir, err := grantDirOf(b.cfg)
	if err != nil {
		return err
	}
	if err := mounts.Share(b.sb, dir); err != nil {
		return err
	}
	b.mu.Lock()
	b.shared = true
	b.mu.Unlock()
	return nil
}

func (b *broker) adoptShared() {
	if !mounts.IsShared(b.sb, b.cfg.SandboxGrantDir) {
		return
	}
	b.mu.Lock()
	b.shared, b.shareAsked = true, true
	b.mu.Unlock()
}

func (b *broker) event(kind, id string) {
	line, _ := json.Marshal(map[string]string{"event": kind, "id": id})
	b.mu.Lock()
	defer b.mu.Unlock()
	for ch := range b.watches {
		select {
		case ch <- line:
		default:
		}
	}
}

// watching goes out once ch is registered: a client that reads the state after it misses no change
func (b *broker) streamEvents(conn *net.UnixConn) {
	ch := make(chan []byte, 16)
	b.mu.Lock()
	b.watches[ch] = true
	b.mu.Unlock()
	defer func() {
		b.mu.Lock()
		delete(b.watches, ch)
		b.mu.Unlock()
	}()
	if _, err := conn.Write([]byte(`{"event":"watching","id":""}` + "\n")); err != nil {
		return
	}
	closed := make(chan struct{})
	go func() {
		_, _ = bufio.NewReader(conn).ReadByte()
		close(closed)
	}()
	for {
		select {
		case line := <-ch:
			if _, err := conn.Write(append(line, '\n')); err != nil {
				return
			}
		case <-closed:
			return
		}
	}
}
