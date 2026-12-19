package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"time"

	"github.com/orbit-online/agent-sandbox/internal/hookout"
)

var netHookTimeout = 30 * time.Second

func (n *netSetup) hooks(pid int) []warning {
	if len(n.Hooks) == 0 {
		return nil
	}
	ns, err := openSandbox(pid)
	if err != nil {
		return []warning{{Text: fmt.Sprintf("The network hooks didn't run (%v), so the sandbox starts without what "+
			"they set up.", err)}}
	}
	defer closeNs(ns)
	var warnings []warning
	for _, hook := range n.Hooks {
		out := hookout.NewTail(hostOut)
		if err := runIn(n.Nsenter, hook, ns, out); err != nil {
			slog.Error("Network hook failed", "hook", hook, "err", err)
			warnings = append(warnings, warning{
				Text:   fmt.Sprintf("The network hook %s failed, so the sandbox starts without what it sets up.", hookout.Name(hook)),
				Detail: hookout.Report(hook, err, out),
			})
		}
	}
	return warnings
}

type sandboxHooks struct {
	Exe  string `json:"exe"`            // The wrapper
	Name string `json:"name,omitempty"` // The launcher's, empty for the default one
}

const hookReportsMax = 16 << 10

func (h *sandboxHooks) start(pid int) []warning {
	args := []string{"start", strconv.Itoa(pid)}
	if h.Name != "" {
		args = append(args, "--name="+h.Name)
	}
	cmd := exec.Command(h.Exe, args...)
	reports := &limitedBuffer{max: hookReportsMax}
	cmd.Stdout, cmd.Stderr = reports, hostOut
	err := cmd.Run()
	var exit *exec.ExitError
	switch {
	case err == nil:
		return nil
	case errors.As(err, &exit) && exit.ExitCode() == 3:
		return []warning{{Text: "A start hook on the host failed, so the sandbox starts without what it sets up.",
			Detail: strings.TrimRight(reports.String(), "\n")}}
	default:
		return []warning{{Text: fmt.Sprintf("The start hooks on the host didn't run (%s: %v), so the sandbox starts "+
			"without what they set up.", h.Exe, err)}}
	}
}

// Never fails the writer
type limitedBuffer struct {
	max int
	buf bytes.Buffer
}

func (b *limitedBuffer) Write(p []byte) (int, error) {
	if room := b.max - b.buf.Len(); room > 0 {
		b.buf.Write(p[:min(len(p), room)])
	}
	return len(p), nil
}

func (b *limitedBuffer) String() string { return b.buf.String() }

func runIn(nsenter, hook string, ns []*os.File, out io.Writer) error {
	ctx, cancel := context.WithTimeout(context.Background(), netHookTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, nsenter, "--user=/proc/self/fd/3", "--net=/proc/self/fd/4", "--preserve-credentials",
		"--keep-caps", hook)
	cmd.ExtraFiles = ns
	cmd.Env = noEnv
	cmd.Stdout, cmd.Stderr = out, out
	// What it left running holding its output doesn't hold the start up
	cmd.WaitDelay = time.Second
	err := cmd.Run()
	if ctx.Err() != nil {
		return fmt.Errorf("killed after %s", netHookTimeout)
	}
	if errors.Is(err, exec.ErrWaitDelay) {
		slog.Warn("Network hook left a process holding its output, which no longer reaches the journal", "hook", hook)
		return nil
	}
	return err
}
