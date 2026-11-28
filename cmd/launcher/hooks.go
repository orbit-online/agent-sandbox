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

// The hooks bwrap's helper runs once the sandbox's netns is set up: the NixOS module's start hooks through
// sandbox-hooks, then the launcher's permissions.network.hooks. What fails becomes a warning on the splash, with the
// failed hook's report (hookout.Report) in the box of the launcher's lines

// A hook of permissions.network.hooks gets this long
var netHookTimeout = 30 * time.Second

// hooks runs permissions.network.hooks in the netns of pid as its owner, and says which failed, with why and the last
// of its output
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

// The hooks of agent-sandbox.hooks (NixOS module), which sandbox-hooks runs with the capabilities each declares
type sandboxHooks struct {
	Exe  string `json:"exe"`            // The wrapper
	Name string `json:"name,omitempty"` // The launcher's, empty for the default one
}

// The most the launcher keeps of the reports of the start hooks that failed
const hookReportsMax = 16 << 10

// start runs the start hooks for the sandbox of pid, and says what failed: sandbox-hooks reports each hook that
// failed on its stdout (hookout.Report), its log and the hooks' output whole going to the journal on its stderr, a
// journal stream it writes priorities to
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

// limitedBuffer keeps the first max bytes written to it and drops the rest, never failing the writer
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

// runIn runs a hook of permissions.network.hooks in ns (openNs) as the owner of the user namespace, as ipIn runs ip
func runIn(nsenter, hook string, ns []*os.File, out io.Writer) error {
	ctx, cancel := context.WithTimeout(context.Background(), netHookTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, nsenter, "--user=/proc/self/fd/3", "--net=/proc/self/fd/4", "--preserve-credentials",
		"--keep-caps", hook)
	cmd.ExtraFiles = ns
	cmd.Env = noEnv
	cmd.Stdout, cmd.Stderr = out, out
	// What it left running holding its output doesn't hold the start up, see hookout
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
