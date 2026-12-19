package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestRelaunch(t *testing.T) {
	w := newWorld(t)
	msgs := notifySocket(t)
	w.cfg.Relaunch = 75
	splashIn := filepath.Join(w.dir, "splash-in")
	w.cfg.Splash = []string{fakeSplash(w, splashIn)}
	w.cfg.NixpakLauncher = w.script("nixpak", `echo "agent-sandbox: ready"; sleep 1; exit 75`)
	vars := filepath.Join(w.dir, "runtime", "app.vars")
	var exit exitError
	if err := superviseOnce(w.cfg, vars, []string{"A=1", "B=2"}, []string{"claude://x"}); !errors.As(err, &exit) || exit != 75 {
		t.Fatalf("Ended with %v", err)
	}
	expectMsg(t, msgs, "READY=1")
	if in, _ := os.ReadFile(splashIn); strings.Contains(string(in), `"error"`) {
		t.Errorf("The splash got:\n%s", in)
	}
	if data, err := os.ReadFile(vars); err != nil || string(data) != "A=1\x00B=2" {
		t.Errorf("The vars file %q (%v)", data, err)
	}
	if fi, err := os.Stat(vars); err != nil || fi.Mode().Perm() != 0o600 {
		t.Errorf("The vars file's mode: %v", err)
	}
	if _, err := os.Stat(relaunchFile(w.cfg)); err != nil {
		t.Fatalf("No marker: %v", err)
	}

	os.Remove(w.log)
	w.cfg.NixpakLauncher = w.script("nixpak", `echo "agent-sandbox: ready"`)
	if err := superviseOnce(w.cfg, vars, []string{"A=1", "B=2"}, []string{"claude://x"}); err != nil {
		t.Fatal(err)
	}
	if c := w.calls(); !strings.Contains(c, "nixpak --app-arg\n") || strings.Contains(c, "claude://x") {
		t.Errorf("Calls:\n%s", c)
	}
	if _, err := os.Stat(relaunchFile(w.cfg)); err == nil {
		t.Error("The marker outlived the relaunch")
	}
}

func TestRelaunchBeforeReady(t *testing.T) {
	w := newWorld(t)
	notifySocket(t)
	w.cfg.Relaunch = 75
	w.cfg.NixpakLauncher = w.script("nixpak", "exit 75")
	vars := filepath.Join(w.dir, "runtime", "app.vars")
	var exit exitError
	if err := superviseOnce(w.cfg, vars, []string{"A=1"}, nil); !errors.As(err, &exit) || exit != 1 {
		t.Fatalf("Ended with %v", err)
	}
	if _, err := os.Stat(vars); err == nil {
		t.Error("A vars file after a failed start")
	}
	if _, err := os.Stat(relaunchFile(w.cfg)); err == nil {
		t.Error("A marker after a failed start")
	}
}

func TestRelaunchOff(t *testing.T) {
	w := newWorld(t)
	notifySocket(t)
	splashIn := filepath.Join(w.dir, "splash-in")
	w.cfg.Splash = []string{fakeSplash(w, splashIn)}
	w.cfg.NixpakLauncher = w.script("nixpak", `echo "agent-sandbox: ready"; sleep 1; exit 75`)
	var exit exitError
	if err := superviseOnce(w.cfg, filepath.Join(w.dir, "runtime", "app.vars"), nil, nil); !errors.As(err, &exit) || exit != 75 {
		t.Fatalf("Ended with %v", err)
	}
	if in, _ := os.ReadFile(splashIn); !strings.Contains(string(in), `"error"`) {
		t.Errorf("The splash got:\n%s", in)
	}
	if _, err := os.Stat(relaunchFile(w.cfg)); err == nil {
		t.Error("A marker without a relaunch status")
	}
	w.cfg.Tools.Systemctl = w.script("systemctl", `case "$*" in *ActiveState*) echo inactive;; esac`)
	if err := startUnit(w.cfg, "config.json", nil, nil); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(w.calls(), "RestartForceExitStatus") {
		t.Errorf("Calls:\n%s", w.calls())
	}
}

func TestRelaunchUnit(t *testing.T) {
	w := newWorld(t)
	w.cfg.Relaunch = 75
	w.cfg.Tools.Systemctl = w.script("systemctl", `case "$*" in *ActiveState*) echo inactive;; esac`)
	if err := startUnit(w.cfg, "config.json", nil, nil); err != nil {
		t.Fatal(err)
	}
	if c := w.calls(); !strings.Contains(c, "-p RestartForceExitStatus=75 ") {
		t.Errorf("Calls:\n%s", c)
	}
}
