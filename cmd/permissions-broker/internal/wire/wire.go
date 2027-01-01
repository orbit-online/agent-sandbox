// Package wire is the protocol of the broker on request.sock and control.sock, as its clients speak it
package wire

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"strings"
	"time"
)

const (
	AskTimeout     = 2 * time.Minute
	OptionsTimeout = 10 * time.Minute
)

// Request is a request on request.sock, or an operation on control.sock
type Request struct {
	Async      bool            `json:"async,omitempty"`
	Op         string          `json:"op"`
	Capability string          `json:"capability,omitempty"`
	Params     json.RawMessage `json:"params,omitempty"`
	Reason     string          `json:"reason,omitempty"`
	Lease      string          `json:"lease,omitempty"`
	Grant      string          `json:"grant,omitempty"`
	// call: Params holds the bounding arguments, Arguments the free ones
	Command   string          `json:"command,omitempty"`
	Arguments json.RawMessage `json:"arguments,omitempty"`
	Code      string          `json:"code,omitempty"`
	// approve or control.sock: the answer to a pending request
	Pending string `json:"pending,omitempty"`
	Allow   bool   `json:"allow,omitempty"`
	// control.sock, end: the ended grants whose holders to end
	Grants []string `json:"grants,omitempty"`
}

// ErrNotRunning is the error of Call when nothing listens at the socket
var ErrNotRunning = errors.New("The permissions broker isn't running")

func Call(socket string, req Request, res any) error {
	return CallContext(context.Background(), socket, req, res)
}

// CallContext hangs up when ctx ends, which withdraws a blocking request
func CallContext(ctx context.Context, socket string, req Request, res any) error {
	conn, err := new(net.Dialer).DialContext(ctx, "unix", socket)
	if err != nil {
		return fmt.Errorf("%w: %w", ErrNotRunning, err)
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	err = exchange(conn, req, res)
	if ctx.Err() != nil {
		return fmt.Errorf("Stopped waiting for the broker: %w", context.Cause(ctx))
	}
	return err
}

func exchange(conn net.Conn, req Request, res any) error {
	_ = conn.SetDeadline(time.Now().Add(AskTimeout + OptionsTimeout + time.Minute))
	if err := json.NewEncoder(conn).Encode(req); err != nil {
		return err
	}
	var raw json.RawMessage
	if err := json.NewDecoder(conn).Decode(&raw); err != nil {
		return fmt.Errorf("Reading the broker's answer: %w", err)
	}
	var answer struct {
		Error string `json:"error"`
	}
	if err := json.Unmarshal(raw, &answer); err != nil {
		return fmt.Errorf("Reading the broker's answer: %w", err)
	}
	if answer.Error != "" {
		return errors.New(strings.TrimSpace(answer.Error))
	}
	if err := json.Unmarshal(raw, res); err != nil {
		return fmt.Errorf("Reading the broker's answer: %w", err)
	}
	return nil
}
