package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestConfigAgent(t *testing.T) {
	dir := t.TempDir()
	const rule = `"stateRoot": "/s", "stateDir": "/s/a", "runtimeDir": "agent-sandbox"`
	for _, c := range []struct{ json, want string }{{`{` + rule + `}`, "The agent"},
		{`{"agent": "Claude", ` + rule + `}`, "Claude"}} {
		p := filepath.Join(dir, "config.json")
		if err := os.WriteFile(p, []byte(c.json), 0o644); err != nil {
			t.Fatal(err)
		}
		cfg, err := readConfig(p)
		if err != nil {
			t.Fatal(err)
		}
		if cfg.Agent != c.want {
			t.Errorf("%s: agent %q, want %q", c.json, cfg.Agent, c.want)
		}
	}
}

func TestConfigRule(t *testing.T) {
	p := filepath.Join(t.TempDir(), "config.json")
	cfg := `{"stateRoot": "/s", "stateDir": "/t/a", "runtimeDir": "agent-sandbox"}`
	if err := os.WriteFile(p, []byte(cfg), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := readConfig(p); err == nil || !strings.Contains(err.Error(), "isn't directly in the state root") {
		t.Errorf("A state dir outside the state root: %v", err)
	}
}
