package main

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/notify"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/wire"
	"github.com/pquerna/otp/totp"
	"pgregory.net/rapid"
)

const testSecret = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"

func enrollTest(t *testing.T, b *broker) *fakeClock {
	t.Helper()
	b.cfg.TOTP = true
	b.cfg.StateRoot = t.TempDir()
	dir := filepath.Join(b.cfg.StateRoot, ".totp")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "secret"), []byte(testSecret), 0600); err != nil {
		t.Fatal(err)
	}
	c := newFakeClock()
	b.clock = c
	return c
}

func TestTOTPMCP(t *testing.T) {
	b, _, _ := commandBroker(t, "cat")
	h := newHeldAsker()
	b.ask = h.ask
	clock := enrollTest(t, b)
	sock := filepath.Join(t.TempDir(), "request.sock")
	ln, err := listen(sock)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go b.serveOn(ln, b.handleRequest)
	client := mcpSessionWithTOTP(t, sock, true)
	call := func(name string, args map[string]any) string {
		t.Helper()
		res, err := client.CallTool(t.Context(), &mcp.CallToolParams{Name: name, Arguments: args})
		if err != nil {
			t.Fatal(err)
		}
		text := res.Content[0].(*mcp.TextContent).Text
		if res.IsError {
			t.Fatal(text)
		}
		return text
	}
	var result struct {
		Ticket *ticket
		Grant  *grant
	}
	prepared := call("request", map[string]any{"capability": "thing", "params": map[string]any{"path": "/a"}, "reason": "test", "lease": "PT5M"})
	if err := json.Unmarshal([]byte(prepared), &result); err != nil || result.Ticket == nil || result.Ticket.Summary == "" || result.Ticket.Scope == "" || len(b.grantViews()) != 0 {
		t.Fatal(prepared)
	}
	h.waitAsked(t, result.Ticket.Summary, nil)
	if err := b.answer(wire.Request{Pending: "bogus"}); err == nil {
		t.Fatal("unrelated answer accepted")
	}
	code, _ := totp.GenerateCode(testSecret, clock.now())
	granted := call("approve", map[string]any{"id": result.Ticket.ID, "code": code})
	if err := json.Unmarshal([]byte(granted), &result); err != nil || result.Grant == nil || result.Grant.Lease != "PT5M" || string(result.Grant.Params) != string(result.Ticket.Params) {
		t.Fatal(granted)
	}
	select {
	case cause := <-h.causes:
		if !errors.Is(cause, notify.ErrTOTP) {
			t.Fatal(cause)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("notification still up")
	}
	if got := call("wait", map[string]any{"id": result.Ticket.ID}); got != granted {
		t.Fatal(got)
	}
	if err := b.answer(wire.Request{Pending: result.Ticket.ID}); err == nil {
		t.Fatal("late denial accepted")
	}
}

func TestTOTPRequest(t *testing.T) {
	for _, action := range []string{"allow", "deny", "window", "wrong", "timeout", "totp"} {
		t.Run(action, func(t *testing.T) {
			b, _, _ := commandBroker(t, "cat")
			h := newHeldAsker()
			b.ask = h.ask
			clock := enrollTest(t, b)
			p := peerAt(t, os.Getpid())
			send := func(r wire.Request) response { return b.handleRequest(nil, p, r) }
			r := req("thing", `{"path":"/a"}`, "PT5M")
			r.Async = true
			res := send(r)
			if res.Ticket == nil {
				t.Fatal(res.Error)
			}
			tk := res.Ticket
			h.waitAsked(t, tk.Summary, nil)
			if again := send(r); again.Error == "" {
				t.Fatal("duplicate prompt")
			}
			code, _ := totp.GenerateCode(testSecret, clock.now())
			approve := wire.Request{Op: "approve", Pending: tk.ID, Code: code, Capability: "other", Lease: "PT8H", Params: json.RawMessage(`{}`)}
			wait := wire.Request{Op: "wait", Pending: tk.ID}
			lease := r.Lease
			switch action {
			case "allow", "deny":
				h.answer(t, tk.Summary, action)
			case "window":
				lease = "PT1M"
				if err := b.answer(wire.Request{Pending: tk.ID, Allow: true, Lease: lease}); err != nil {
					t.Fatal(err)
				}
			case "wrong":
				wrong := approve
				wrong.Code = "xxxxxx"
				if send(wrong).Error == "" || send(approve).Error == "" {
					t.Fatal("more than one attempt")
				}
				h.answer(t, tk.Summary, "allow")
			case "timeout":
				clock.advance(wire.AskTimeout)
			case "totp":
				if result := send(approve); result.Grant == nil {
					t.Fatal(result.Error)
				}
			}
			result := send(wait)
			if action == "deny" || action == "timeout" {
				if result.Error == "" || len(b.grantViews()) != 0 {
					t.Fatal("unexpected grant")
				}
			} else if g := result.Grant; g == nil || g.Lease != lease || g.Capability != r.Capability || string(g.Params) != string(r.Params) || len(b.grantViews()) != 1 {
				t.Fatalf("wrong result %+v", result)
			}
			if send(approve).Error == "" {
				t.Fatal("accepted late code")
			}
		})
	}
}

func TestConcurrentAnswers(t *testing.T) {
	for range 100 {
		p := &pending{answer: make(chan resolution, 1)}
		wins := make(chan bool, 3)
		for _, how := range []string{howWindow, howTOTP, howButton} {
			go func() { wins <- p.resolve(decision{How: how, Allow: how != howWindow}, nil) }()
		}
		<-p.answer
		count := 0
		for range 3 {
			if <-wins {
				count++
			}
		}
		if count != 1 {
			t.Fatalf("%d answers won", count)
		}
	}
}

func TestTOTPConcurrent(t *testing.T) {
	b := new(broker)
	clock := enrollTest(t, b)
	code, _ := totp.GenerateCode(testSecret, clock.now())
	results := make(chan error, 8)
	for range cap(results) {
		other := &broker{cfg: b.cfg, clock: clock}
		go func() { results <- other.consume(code, clock.now().Add(time.Minute)) }()
	}
	wins := 0
	for range cap(results) {
		if <-results == nil {
			wins++
		}
	}
	if wins != 1 {
		t.Fatalf("%d accepted", wins)
	}
}

func TestTOTPMachine(t *testing.T) {
	rapid.Check(t, func(rt *rapid.T) {
		b := new(broker)
		clock := enrollTest(t, b)
		var highest int64
		for range 20 {
			clock.advance(rapid.SampledFrom([]time.Duration{0, 30 * time.Second, wire.AskTimeout}).Draw(rt, "elapsed"))
			offset := rapid.IntRange(-1, 1).Draw(rt, "offset")
			at := clock.now().Add(time.Duration(offset) * 30 * time.Second)
			step := at.Unix() / 30
			code, _ := totp.GenerateCode(testSecret, at)
			err := b.consume(code, clock.now().Add(wire.AskTimeout))
			if (err == nil) != (step > highest) {
				rt.Fatalf("step %d after %d: %v", step, highest, err)
			}
			if err == nil {
				highest = step
			}
		}
	})
}

func TestTOTPWindows(t *testing.T) {
	for offset := -2; offset <= 2; offset++ {
		b := new(broker)
		clock := enrollTest(t, b)
		at := clock.now().Add(time.Duration(offset) * 30 * time.Second)
		code, err := totp.GenerateCode(testSecret, at)
		if err != nil {
			t.Fatal(err)
		}
		expires := clock.now().Add(wire.AskTimeout)
		err = b.consume(code, expires)
		if (err == nil) != (offset >= -1 && offset <= 1) {
			t.Errorf("offset %d: %v", offset, err)
		}
		if err != nil {
			continue
		}
		if offset == -1 {
			current, _ := totp.GenerateCode(testSecret, clock.now())
			if err := b.consume(current, expires); err != nil {
				t.Errorf("previous code consumed current step: %v", err)
			}
		}
		clock.advance(time.Duration(offset+1) * 30 * time.Second)
		restarted := &broker{cfg: b.cfg, clock: clock}
		if restarted.consume(code, expires) == nil {
			t.Errorf("offset %d replayed after restart", offset)
		}
	}
}

func TestTOTPWithoutEnrollment(t *testing.T) {
	b, _, _ := commandBroker(t, "cat", "allow")
	b.cfg.StateRoot = t.TempDir()
	b.cfg.TOTP = true
	sock := filepath.Join(t.TempDir(), "request.sock")
	ln, err := listen(sock)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go b.serveOn(ln, b.handleRequest)
	client := mcpSessionWithTOTP(t, sock, true)
	tools, err := client.ListTools(t.Context(), nil)
	if err != nil {
		t.Fatal(err)
	}
	for _, tool := range tools.Tools {
		if tool.Name == "wait" || tool.Name == "prepare" || tool.Name == "approve" {
			t.Errorf("advertised %s without enrollment", tool.Name)
		}
	}
	r := req("thing", `{}`, "PT5M")
	r.Op = "prepare"
	if res := b.handleRequest(nil, peerAt(t, os.Getpid()), r); res.Error == "" {
		t.Error("prepared without enrollment")
	}
	out, err := client.CallTool(t.Context(), &mcp.CallToolParams{Name: "request", Arguments: map[string]any{"capability": "thing", "reason": "test", "lease": "PT5M"}})
	if err != nil || out.IsError {
		t.Fatalf("desktop request: %v, %v", out, err)
	}
}
