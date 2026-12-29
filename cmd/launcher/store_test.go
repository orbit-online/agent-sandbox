package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestSyncStoreFresh(t *testing.T) {
	w := newWorld(t)
	planted := filepath.Join(w.cfg.StateDir, "nix/store/planted")
	if err := os.MkdirAll(planted, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(w.dir, "missing"), []byte("stale\n/nix/store/b\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	var seen []float64
	removed := 0
	if err := syncStore(w.cfg, func() { removed++ }, func(f float64) { seen = append(seen, f) }); err != nil {
		t.Fatal(err)
	}
	if removed != 1 {
		t.Errorf("Told of the removal %d times", removed)
	}
	if _, err := os.Stat(planted); err == nil {
		t.Error("nix/ kept without a record")
	}
	c := w.calls()
	if !strings.Contains(c, "nix-store --export /nix/store/b\n") || !strings.Contains(c, "store-import /nix/store/roots\n") {
		t.Errorf("Calls:\n%s", c)
	}
	imported, _ := os.ReadFile(filepath.Join(w.dir, "imported"))
	if len(imported) != 2000 {
		t.Errorf("Imported %d bytes", len(imported))
	}
	if len(seen) == 0 || seen[len(seen)-1] > 0.99 || seen[len(seen)-1] < 0.9 {
		t.Errorf("Progress %v", seen)
	}
	// Recorded: the next sync leaves nix/ alone and finds the store current
	if err := os.MkdirAll(planted, 0o755); err != nil {
		t.Fatal(err)
	}
	os.Remove(filepath.Join(w.dir, "missing"))
	if err := syncStore(w.cfg, func() { removed++ }, nil); err != nil {
		t.Fatal(err)
	}
	if removed != 1 {
		t.Errorf("Told of a removal with the store recorded: %d", removed)
	}
	if _, err := os.Stat(planted); err != nil {
		t.Error("nix/ deleted though recorded")
	}
}

func TestSyncStoreSwapped(t *testing.T) {
	w := newWorld(t)
	if err := syncStore(w.cfg, nil, nil); err != nil {
		t.Fatal(err)
	}
	store := filepath.Join(w.cfg.StateDir, "nix/store")
	if err := os.Rename(store, store+".orig"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(w.dir, store); err != nil {
		t.Fatal(err)
	}
	if err := syncStore(w.cfg, nil, nil); err == nil || !strings.Contains(err.Error(), "is a link") {
		t.Errorf("A link: %v", err)
	}
	os.Remove(store)
	if err := os.Mkdir(store, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := syncStore(w.cfg, nil, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(store + ".orig"); err == nil {
		t.Error("nix/ kept with a store directory not the one recorded")
	}
}

func TestSyncStoreElsewhere(t *testing.T) {
	w := newWorld(t)
	w.cfg.NixDir = filepath.Join(w.dir, "disk/app-nix")
	w.cfg.StoreDir = filepath.Join(w.dir, "disk/store")
	planted := filepath.Join(w.cfg.NixDir, "planted")
	if err := os.MkdirAll(planted, 0o755); err != nil {
		t.Fatal(err)
	}
	other := filepath.Join(w.dir, "disk/other-nix-store.id")
	if err := os.WriteFile(other, []byte("1:2\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := syncStore(w.cfg, nil, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(planted); err == nil {
		t.Error("The source of /nix kept without a record")
	}
	if _, err := os.Stat(filepath.Join(w.cfg.StateDir, "nix")); err == nil {
		t.Error("nix/ made in the state dir")
	}
	recorded, _ := os.ReadFile(filepath.Join(w.dir, "disk/app-nix-store.id"))
	if string(recorded) != devIno(w.cfg.StoreDir)+"\n" || devIno(w.cfg.StoreDir) == "" {
		t.Errorf("Recorded %q", recorded)
	}
	if kept, _ := os.ReadFile(other); string(kept) != "1:2\n" {
		t.Errorf("The record of another store: %q", kept)
	}
	if _, err := os.Stat(filepath.Join(w.cfg.StateDir, "nix-store.id")); err == nil {
		t.Error("Recorded in the state dir")
	}
	if c := w.calls(); !strings.Contains(c, "state "+w.cfg.NixDir+" "+w.cfg.StoreDir+" -- store-missing ") {
		t.Errorf("Calls:\n%s", c)
	}
}
