package main

import (
	"bytes"
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestSuperviseReady(t *testing.T) {
	w := newWorld(t)
	msgs := notifySocket(t)
	splashIn := filepath.Join(w.dir, "splash-in")
	w.cfg.Splash = []string{fakeSplash(w, splashIn)}
	w.cfg.NixpakLauncher = w.script("nixpak", `echo starting >&2; echo "agent-sandbox: ready"; sleep 1; echo bye`)
	done := make(chan error, 1)
	go func() { done <- supervise(w.cfg, []string{"A=1"}, []string{"claude://x"}) }()
	expectMsg(t, msgs, "READY=1")
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if c := w.calls(); !strings.Contains(c, "nixpak --app-arg claude://x") ||
		!strings.Contains(c, "state "+w.cfg.Home+" -- home") || !strings.Contains(c, "nix-store --add-root") {
		t.Errorf("Calls:\n%s", c)
	}
	in, _ := os.ReadFile(splashIn)
	if !strings.Contains(string(in), `"text":"Starting the D-Bus proxy"`) || strings.Contains(string(in), `"error"`) {
		t.Errorf("The splash got:\n%s", in)
	}
	if _, err := os.Stat(resultFile(w.cfg)); err == nil {
		t.Error("A result file after a start")
	}
}

func TestSuperviseRefusal(t *testing.T) {
	w := newWorld(t)
	msgs := notifySocket(t)
	w.cfg.Binds = []bindSource{{Src: filepath.Join(w.dir, "absent")}}
	w.cfg.NixpakLauncher = w.script("nixpak", "")
	var exit exitError
	if err := supervise(w.cfg, nil, nil); !errors.As(err, &exit) || exit != 1 {
		t.Fatalf("Refused with %v", err)
	}
	expectMsg(t, msgs, "READY=1")
	msg, _ := os.ReadFile(resultFile(w.cfg))
	if !strings.Contains(string(msg), "Bind source "+filepath.Join(w.dir, "absent")+" is missing") {
		t.Errorf("Result %q", msg)
	}
	if strings.Contains(w.calls(), "nixpak") {
		t.Error("Ran nixpak's launcher after a refusal")
	}
}

func TestSuperviseAppFails(t *testing.T) {
	w := newWorld(t)
	notifySocket(t)
	splashIn := filepath.Join(w.dir, "splash-in")
	w.cfg.Splash = []string{fakeSplash(w, splashIn)}
	w.cfg.NixpakLauncher = w.script("nixpak", "echo 'bwrap: no such file' >&2; exit 3")
	var exit exitError
	if err := supervise(w.cfg, nil, nil); !errors.As(err, &exit) || exit != 3 {
		t.Fatalf("Ended with %v", err)
	}
	in, _ := os.ReadFile(splashIn)
	if !strings.Contains(string(in), `"error":"The app didn't start (exit status 3)."`) ||
		!strings.Contains(string(in), "bwrap: no such file") {
		t.Errorf("The splash got:\n%s", in)
	}
}

func TestTail(t *testing.T) {
	tl := &tail{max: 10}
	for _, l := range []string{"one", "two", "three", "a very long line"} {
		tl.add(l)
	}
	if got := tl.String(); got != "a very long line" {
		t.Errorf("Tail %q", got)
	}
	tl = &tail{max: 10}
	tl.add("ab")
	tl.add("cd")
	if got := tl.String(); got != "ab\ncd" {
		t.Errorf("Tail %q", got)
	}
}

func TestNoSplash(t *testing.T) {
	w := newWorld(t)
	msgs := notifySocket(t)
	w.cfg.Splash = []string{filepath.Join(w.dir, "absent")}
	w.cfg.NixpakLauncher = w.script("nixpak", `echo "agent-sandbox: ready"`)
	done := make(chan error, 1)
	go func() { done <- supervise(w.cfg, nil, nil) }()
	expectMsg(t, msgs, "READY=1")
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("supervise didn't end with the app")
	}
}

// fakeSplash records what the splash is told in path, and closes as the user would once it shows an error
func fakeSplash(w *world, path string) string {
	return w.script("splash", `while read -r l; do echo "$l" >>`+path+`; case $l in *'"error"'*) exit;; esac; done`)
}

// fakeJournal is journalctl answering from the world's files: follow (the host side's entries as they come), host
// (all of them once), history (supervise's lines, newest first), warnings (the host side's) and sandbox (the sandbox's)
func fakeJournal(w *world) {
	w.cfg.Journal, w.cfg.SandboxJournal = "app-test", "app-test_sandbox"
	w.cfg.Tools.SystemdCat = w.script("systemd-cat", "cat >/dev/null")
	d := w.dir
	w.cfg.Tools.Journalctl = w.script("journalctl", `case "$*" in
*--follow*) sleep 0.3; cat `+d+`/follow 2>/dev/null; exec sleep 30;;
*--reverse*) cat `+d+`/history 2>/dev/null;;
*--priority=warning*) cat `+d+`/warnings 2>/dev/null;;
*_sandbox*) cat `+d+`/sandbox 2>/dev/null;;
*) cat `+d+`/host 2>/dev/null;;
esac`)
}

func (w *world) file(name, data string) {
	w.t.Helper()
	if err := os.WriteFile(filepath.Join(w.dir, name), []byte(data), 0o644); err != nil {
		w.t.Fatal(err)
	}
}

func TestSuperviseSteps(t *testing.T) {
	w := newWorld(t)
	msgs := notifySocket(t)
	fakeJournal(w)
	splashIn := filepath.Join(w.dir, "splash-in")
	w.cfg.Splash = []string{fakeSplash(w, splashIn)}
	w.file("history", `{"SYSLOG_IDENTIFIER":"app-test","MESSAGE":"level=INFO msg=Started prepared=1s proxy=2s sandbox=3s ready=10s"}
`)
	w.file("follow", `{"SYSLOG_IDENTIFIER":"dbus-proxy","MESSAGE":"level=INFO msg=Listening path=/x"}
{"SYSLOG_IDENTIFIER":"dbus-proxy","MESSAGE":"level=WARN msg=Refused member=\"x msg=Step step=network\""}
{"SYSLOG_IDENTIFIER":"app-test","MESSAGE":"level=INFO msg=Step step=sandbox"}
`)
	// A marker the follower didn't get before the ready line, which the files have
	w.file("host", `{"SYSLOG_IDENTIFIER":"app-test","MESSAGE":"level=INFO msg=Step step=network"}
`)
	w.cfg.NixpakLauncher = w.script("nixpak", `sleep 1; echo "agent-sandbox: ready"`)
	var buf bytes.Buffer
	prev := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(&buf, nil)))
	defer slog.SetDefault(prev)
	if err := supervise(w.cfg, nil, nil); err != nil {
		t.Fatal(err)
	}
	expectMsg(t, msgs, "READY=1")
	in, _ := os.ReadFile(splashIn)
	if !strings.Contains(string(in), `"text":"Connecting the sandbox to the network","progress":`) ||
		strings.Contains(string(in), "Starting Test App") || !strings.Contains(string(in), `{"progress":`) {
		t.Errorf("The splash got:\n%s", in)
	}
	if !strings.Contains(buf.String(), "msg=Started prepared=") || !strings.Contains(buf.String(), " sandbox=") ||
		!strings.Contains(buf.String(), " network=") {
		t.Errorf("Logged:\n%s", buf.String())
	}
}

// The output of the app reaches the splash through the pipe alone, and goes to no journal (L19, S15)
func TestSuperviseFailureLogs(t *testing.T) {
	w := newWorld(t)
	notifySocket(t)
	fakeJournal(w)
	splashIn := filepath.Join(w.dir, "splash-in")
	w.cfg.Splash = []string{fakeSplash(w, splashIn)}
	w.file("warnings", `{"SYSLOG_IDENTIFIER":"app-test","MESSAGE":"level=WARN msg=\"No uplink yet\""}
`)
	w.file("sandbox", `{"SYSLOG_IDENTIFIER":"app-test","MESSAGE":"planted"}
`)
	w.cfg.NixpakLauncher = w.script("nixpak", "echo 'app says hi'; echo 'probe: no peer' >&2; exit 3")
	if err := supervise(w.cfg, nil, nil); err == nil {
		t.Fatal("Started")
	}
	in, _ := os.ReadFile(splashIn)
	if !strings.Contains(string(in), `"host":"app-test: No uplink yet"`) ||
		!strings.Contains(string(in), `app says hi`) || !strings.Contains(string(in), `probe: no peer`) ||
		strings.Contains(string(in), "planted") {
		t.Errorf("The splash got:\n%s", in)
	}
	if c := w.calls(); strings.Contains(c, w.cfg.SandboxJournal) {
		t.Errorf("Used the namespace of the sandbox:\n%s", c)
	}
	if msg, _ := os.ReadFile(resultFile(w.cfg)); string(msg) != "The app didn't start (exit status 3).\napp-test: No uplink yet\n" {
		t.Errorf("Result %q", msg)
	}
}

func TestSuperviseStateWarning(t *testing.T) {
	w := newWorld(t)
	msgs := notifySocket(t)
	w.cfg.State = w.script("state", `case "$*" in *store-missing*) cat >/dev/null; echo current;; *" home") echo "app-state: Left x as it was" >&2;; esac`)
	w.cfg.NixpakLauncher = w.script("nixpak", `echo "agent-sandbox: ready"`)
	var buf bytes.Buffer
	prev := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(&buf, nil)))
	defer slog.SetDefault(prev)
	if err := supervise(w.cfg, nil, nil); err != nil {
		t.Fatal(err)
	}
	expectMsg(t, msgs, "READY=1")
	if !strings.Contains(buf.String(), `level=WARN msg="Prepare the sandbox's home" output="app-state: Left x as it was"`) {
		t.Errorf("Logged:\n%s", buf.String())
	}
}
