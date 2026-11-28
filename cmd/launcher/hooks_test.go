package main

import (
	"os"
	"strings"
	"testing"
	"time"
)

// The start hooks: their arguments, and a warning for a hook that failed (exit 3), with what sandbox-hooks reported
// of it on stdout, or for sandbox-hooks refusing
func TestSandboxHooksStart(t *testing.T) {
	w := newWorld(t)
	report := "mesh-up: exit status 1\nRTNETLINK answers: File exists"
	for _, tc := range []struct {
		script, text, detail string
	}{
		{"exit 0", "", ""},
		{"printf '" + report + "\\n'; echo 'level=ERROR msg=\"Hook failed\"' >&2; exit 3", "A start hook on the host failed", report},
		{"exit 1", "The start hooks on the host didn't run", ""},
	} {
		exe := w.script("sandbox-hooks", tc.script)
		got := (&sandboxHooks{Exe: exe, Name: "work"}).start(42)
		if tc.text == "" {
			if len(got) != 0 {
				t.Errorf("%s: %+v, want none", tc.script, got)
			}
			continue
		}
		if len(got) != 1 || !strings.Contains(got[0].Text, tc.text) || got[0].Detail != tc.detail {
			t.Errorf("%s: %+v, want %q with %q", tc.script, got, tc.text, tc.detail)
		}
	}
	if !strings.Contains(w.calls(), "sandbox-hooks start 42 --name=work") {
		t.Errorf("calls %q", w.calls())
	}
	(&sandboxHooks{Exe: w.script("sandbox-hooks", "")}).start(7)
	if !strings.Contains(w.calls(), "sandbox-hooks start 7\n") {
		t.Errorf("default launcher: calls %q", w.calls())
	}
}

// A network hook that fails: its report, named, why and the last of its output, in the warning; its output still in
// the journal
func TestNetworkHookReport(t *testing.T) {
	w := newWorld(t)
	var journal strings.Builder
	saved := hostOut
	hostOut = &journal
	t.Cleanup(func() { hostOut = saved })
	nsenter := w.script("nsenter", "echo 'Cannot find device \"mesh-1000\"' >&2; exit 1")
	hook := "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-mesh-addr"
	n := &netSetup{Nsenter: nsenter, Hooks: []string{hook}}
	got := n.hooks(os.Getpid())
	want := "mesh-addr: exit status 1\nCannot find device \"mesh-1000\""
	if len(got) != 1 || !strings.Contains(got[0].Text, "The network hook mesh-addr failed") || got[0].Detail != want {
		t.Errorf("warnings %+v, want %q", got, want)
	}
	if !strings.Contains(journal.String(), "Cannot find device") {
		t.Errorf("journal %q", journal.String())
	}
}

// A network hook that leaves a process holding its output neither holds the start up nor counts as failed
func TestNetworkHookLeavesProcess(t *testing.T) {
	w := newWorld(t)
	nsenter := w.script("nsenter", "sleep 5 &")
	began := time.Now()
	if got := (&netSetup{Nsenter: nsenter, Hooks: []string{"/hook"}}).hooks(os.Getpid()); len(got) != 0 {
		t.Errorf("warnings %+v", got)
	}
	if took := time.Since(began); took > 3*time.Second {
		t.Errorf("Held %v", took)
	}
}
