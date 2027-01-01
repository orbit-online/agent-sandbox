// Package mcpserver is the permissions MCP server of the sandbox, a client of request.sock
package mcpserver

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/wire"
)

type requestIn struct {
	Capability string         `json:"capability" jsonschema:"the capability's id, as list names it"`
	Params     map[string]any `json:"params,omitempty" jsonschema:"the capability's parameters, as list describes them"`
	Reason     string         `json:"reason" jsonschema:"why you need it, in a sentence: the user sees it next to what you ask for"`
	Lease      string         `json:"lease,omitempty" jsonschema:"how long: a duration such as PT1H (the default) or lock (until the screen locks)"`
}

type releaseIn struct {
	Grant string `json:"grant" jsonschema:"the grant's id, from request or status"`
}

var implementation = &mcp.Implementation{Name: "permissions", Version: "0.1.0"}

func Run(socket, commandsPath string, enabled bool) error {
	cmds, err := readCommands(commandsPath)
	if err != nil {
		return err
	}
	return NewServer(socket, cmds, enabled).Run(context.Background(), &mcp.StdioTransport{})
}

// The tools are fixed from the start: Claude Code doesn't pick up tools added later
func NewServer(socket string, cmds []Commands, enabled bool) *mcp.Server {
	n := &nudger{socket: socket, now: time.Now}
	async := enabled && totpReady(socket)
	server := newServer(socket, n, async)
	addCommandTools(server, socket, n, cmds)
	if async {
		addTOTPTools(server, socket, n)
	}
	return server
}

func totpReady(socket string) bool {
	// The broker may still be starting. Keep the ordinary tools available if it stays down.
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	for {
		var res struct {
			TOTP bool `json:"totp"`
		}
		err := wire.CallContext(ctx, socket, wire.Request{Op: "totp"}, &res)
		if !errors.Is(err, wire.ErrNotRunning) {
			return err == nil && res.TOTP
		}
		select {
		case <-ctx.Done():
			return false
		case <-time.After(100 * time.Millisecond):
		}
	}
}

func newServer(socket string, n *nudger, async bool) *mcp.Server {
	behavior := "Waits for the desktop answer, up to two minutes or longer if the Permissions window opens."
	if async {
		behavior = "Returns an existing grant or a ticket for one desktop prompt. Read the capability, summary, parameters, command scope and lease before asking for a fresh code. Use approve with the code or wait for the desktop answer using the same ticket."
	}

	server := mcp.NewServer(implementation, &mcp.ServerOptions{
		Instructions: "Access outside the sandbox that the user grants while it runs: folders, host sockets, " +
			"and host commands, the tools named <capability>_<command>, which ask the user for a grant of their " +
			"capability unless one covers the call. list shows what can be asked for. request asks the user, who " +
			"sees what you ask for and your reason. " + behavior + " A host socket's grant lets anything " +
			"in the sandbox connect at its address under /run/permissions/sockets, which list names; without one " +
			"a connection is closed at once. A grant of port lets the host user reach a port you listen on, at the " +
			"addresses the grant names. Ask only for what the task needs, for as short as it needs, and " +
			"release a grant as soon as you're done with it. A grant belongs to the whole sandbox, not to the " +
			"session that asked: every session can use it, and any can release it. Grants with lease standing " +
			"come from the sandbox's configuration and are there from the start.",
	})
	call := func(ctx context.Context, req wire.Request) (reply, error) { return callBroker(ctx, socket, req) }

	mcp.AddTool(server, &mcp.Tool{Name: "list", Description: "What can be granted, with its parameters, and what is."},
		func(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, any, error) {
			res, err := call(ctx, wire.Request{Op: "list"})
			if err != nil {
				return nil, nil, err
			}
			return n.add(jsonResult(map[string]any{"capabilities": res.Capabilities, "granted": res.Grants}))
		})
	mcp.AddTool(server, &mcp.Tool{Name: "request", Description: "Ask the user for a grant. " + behavior + " The grant includes the address for a " +
		"host socket, the mount path for a folder and the addresses the host " +
		"reaches it at. A host command capability can be asked for ahead of its calls, with the values of its " +
		"bounding arguments as params."},
		func(ctx context.Context, _ *mcp.CallToolRequest, in requestIn) (*mcp.CallToolResult, any, error) {
			params, _ := json.Marshal(in.Params)
			res, err := call(ctx, wire.Request{Op: "request", Async: async, Capability: in.Capability, Params: params, Reason: in.Reason,
				Lease: in.Lease})
			if err != nil {
				return nil, nil, err
			}
			if res.Ticket != nil {
				return jsonResult(map[string]any{"ticket": res.Ticket})
			}
			return n.add(jsonResult(map[string]any{"grant": res.Grant}))
		})
	mcp.AddTool(server, &mcp.Tool{Name: "release", Description: "Give a grant back once you're done with it. " +
		"It ends for the whole sandbox."},
		func(ctx context.Context, _ *mcp.CallToolRequest, in releaseIn) (*mcp.CallToolResult, any, error) {
			if _, err := call(ctx, wire.Request{Op: "release", Grant: in.Grant}); err != nil {
				return nil, nil, err
			}
			return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: "Released"}}}, nil, nil
		})
	mcp.AddTool(server, &mcp.Tool{Name: "status", Description: "The sandbox's live grants, usable from the " +
		"whole sandbox."},
		func(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, any, error) {
			res, err := call(ctx, wire.Request{Op: "status"})
			if err != nil {
				return nil, nil, err
			}
			return n.add(jsonResult(map[string]any{"granted": res.Grants}))
		})
	return server
}

func addTOTPTools(server *mcp.Server, socket string, n *nudger) {
	type waiting struct {
		ID string `json:"id" jsonschema:"the ticket ID returned by request"`
	}
	mcp.AddTool(server, &mcp.Tool{Name: "wait", Description: "Wait for the result of an existing request, including a desktop denial. No second prompt."},
		func(ctx context.Context, _ *mcp.CallToolRequest, in waiting) (*mcp.CallToolResult, any, error) {
			res, err := callBroker(ctx, socket, wire.Request{Op: "wait", Pending: in.ID})
			if err != nil {
				return nil, nil, err
			}
			return n.add(jsonResult(map[string]any{"grant": res.Grant}))
		})
	type approval struct {
		ID   string `json:"id" jsonschema:"the ticket ID returned by request"`
		Code string `json:"code" jsonschema:"the six digits the user just supplied for this request, including leading zeros"`
	}
	mcp.AddTool(server, &mcp.Tool{Name: "approve", Description: "Submit the user's TOTP code once for the grant you just read back. Never repeat the code. One code attempt per ticket. The desktop can still answer after a bad code."},
		func(ctx context.Context, _ *mcp.CallToolRequest, in approval) (*mcp.CallToolResult, any, error) {
			res, err := callBroker(ctx, socket, wire.Request{Op: "approve", Pending: in.ID, Code: in.Code})
			if err != nil {
				return nil, nil, err
			}
			return n.add(jsonResult(map[string]any{"grant": res.Grant}))
		})
}

func jsonResult(v any) (*mcp.CallToolResult, any, error) {
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return nil, nil, err
	}
	return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: string(data)}}}, nil, nil
}

// Preserve the broker's JSON for fields forwarded to the agent.
type reply struct {
	Ticket       json.RawMessage `json:"ticket"`
	Capabilities json.RawMessage `json:"capabilities"`
	Grant        json.RawMessage `json:"grant"`
	Grants       json.RawMessage `json:"grants"`
	Output       string          `json:"output"`
	Mime         string          `json:"mime"`
	Data         []byte          `json:"data"`
}

type heldGrant struct {
	ID      string    `json:"id"`
	Summary string    `json:"summary"`
	Granted time.Time `json:"granted"`
}

func callBroker(ctx context.Context, socket string, req wire.Request) (reply, error) {
	var res reply
	if err := wire.CallContext(ctx, socket, req, &res); err != nil {
		return reply{}, err
	}
	return res, nil
}

var (
	nudgeAfter = 15 * time.Minute
	nudgeEvery = 10 * time.Minute
)

// Channels could push the reminder, but need --channels when Claude Code starts, which the app doesn't pass
type nudger struct {
	socket string
	now    func() time.Time
	mu     sync.Mutex
	last   time.Time
}

func (n *nudger) add(res *mcp.CallToolResult, out any, err error) (*mcp.CallToolResult, any, error) {
	if n == nil || err != nil || res == nil {
		return res, out, err
	}
	if note := n.note(); note != "" {
		res.Content = append(res.Content, &mcp.TextContent{Text: note})
	}
	return res, out, err
}

func (n *nudger) note() string {
	n.mu.Lock()
	defer n.mu.Unlock()
	now := n.now()
	if now.Sub(n.last) < nudgeEvery {
		return ""
	}
	status, err := callBroker(context.Background(), n.socket, wire.Request{Op: "status"})
	if err != nil {
		return ""
	}
	var grants []heldGrant
	if len(status.Grants) > 0 {
		if err := json.Unmarshal(status.Grants, &grants); err != nil {
			return ""
		}
	}
	var held []string
	for _, g := range grants {
		if now.Sub(g.Granted) >= nudgeAfter {
			held = append(held, fmt.Sprintf("%s (grant %s, since %s)", g.Summary, g.ID, g.Granted.Format("15:04")))
		}
	}
	if len(held) == 0 {
		return ""
	}
	n.last = now
	return "The sandbox still holds: " + strings.Join(held, "; ") +
		". Release what you no longer need with the permissions server's release."
}
