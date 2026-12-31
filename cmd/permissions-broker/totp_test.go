package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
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
	b, _, ask := commandBroker(t, "cat")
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
	prepared := call("prepare", map[string]any{"capability": "thing", "params": map[string]any{"path": "/a"}, "reason": "test", "lease": "PT5M"})
	if err := json.Unmarshal([]byte(prepared), &result); err != nil || result.Ticket == nil || result.Ticket.Summary == "" || result.Ticket.Scope == "" || len(b.grantViews()) != 0 {
		t.Fatal(prepared)
	}
	code, _ := totp.GenerateCode(testSecret, clock.now())
	granted := call("approve", map[string]any{"id": result.Ticket.ID, "code": code})
	if err := json.Unmarshal([]byte(granted), &result); err != nil || result.Grant == nil || result.Grant.Lease != "PT5M" || string(result.Grant.Params) != string(result.Ticket.Params) || ask.count() != 0 {
		t.Fatal(granted)
	}
}

func TestTOTPRequest(t *testing.T) {
	b, _, _ := commandBroker(t, "cat")
	p := peerAt(t, os.Getpid())
	send := func(r wire.Request) response { return b.handleRequest(nil, p, r) }
	r := req("thing", `{"path":"/a"}`, "PT5M")
	r.Op = "prepare"
	if send(r).Error == "" || send(wire.Request{Op: "approve"}).Error == "" {
		t.Fatal("enabled by default")
	}
	clock := enrollTest(t, b)
	a := send(r).Ticket
	clock.advance(wire.AskTimeout)
	code, _ := totp.GenerateCode(testSecret, clock.now())
	approve := wire.Request{Op: "approve", Pending: a.ID, Code: code, Capability: "other", Params: json.RawMessage(`{}`), Lease: "PT8H"}
	if send(approve).Error == "" {
		t.Fatal("expired ticket accepted")
	}
	approve.Pending = send(r).Ticket.ID
	wrong := approve
	wrong.Code, _ = totp.GenerateCode(testSecret, clock.now().Add(-60*time.Second))
	if send(wrong).Error == "" || send(approve).Error == "" {
		t.Fatal("failed attempt did not burn ticket")
	}
	approve.Pending = send(r).Ticket.ID
	if send(approve).Error == "" {
		t.Fatal("no backoff")
	}
	clock.advance(5 * time.Second)
	approve.Pending = send(r).Ticket.ID
	g := send(approve).Grant
	if g == nil || g.Lease != r.Lease || string(g.Params) != string(r.Params) || g.Capability != r.Capability {
		t.Fatalf("changed grant: %+v", g)
	}
	if send(approve).Error == "" {
		t.Fatal("reused ticket")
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
		var tickets []*ticket
		var highest int64
		used := map[string]bool{}
		for range 20 {
			switch rapid.IntRange(0, 2).Draw(rt, "action") {
			case 0:
				tk := new(ticket)
				if b.prepare(tk) == nil {
					tickets = append(tickets, tk)
				}
			case 1:
				clock.advance(rapid.SampledFrom([]time.Duration{30 * time.Second, wire.AskTimeout}).Draw(rt, "elapsed"))
			case 2:
				if len(tickets) == 0 {
					continue
				}
				tk := tickets[rapid.IntRange(0, len(tickets)-1).Draw(rt, "ticket")]
				offset := rapid.IntRange(-1, 1).Draw(rt, "offset")
				at := clock.now().Add(time.Duration(offset) * 30 * time.Second)
				step := at.Unix() / 30
				code, _ := totp.GenerateCode(testSecret, at)
				want := clock.now().Before(tk.Expires) && step > highest && !used[tk.ID]
				got, err := b.approve(tk.ID, code)
				if (err == nil) != want || want && got != tk {
					rt.Fatalf("want %v, got %v", want, err)
				}
				if want {
					highest = step
				}
				used[tk.ID] = true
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
		if tool.Name == "prepare" || tool.Name == "approve" {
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
