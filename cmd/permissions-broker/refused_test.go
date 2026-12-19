package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/hostsock"
)

func TestSocketLinkedMatch(t *testing.T) {
	b, _ := testBroker(t, "allow")
	c := testSocket(t, b, "a")
	dir := filepath.Dir(c.glob)
	bus := startEcho(t, t.TempDir(), "bus")
	t.Cleanup(bus.stop)
	if err := os.Symlink(bus.path, filepath.Join(dir, "evil.sock")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "file.sock"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	linkedDir := filepath.Join(t.TempDir(), "linked")
	if err := os.Symlink(dir, linkedDir); err != nil {
		t.Fatal(err)
	}
	found, err := c.globMatches()
	if err != nil || len(found) != 1 || found["a"] == "" {
		t.Errorf("Instances %v, %v: want a alone", found, err)
	}
	c.glob = linkedDir + "/*.sock"
	if found, err := c.globMatches(); err != nil || len(found) != 0 {
		t.Errorf("Instances through a linked directory %v, %v", found, err)
	}
}

func TestSocketLinkSwapped(t *testing.T) {
	b, _ := testBroker(t, "allow")
	dir := t.TempDir()
	e := startEcho(t, dir, "agent.sock")
	t.Cleanup(e.stop)
	c := &capability{Name: "agent", Type: "socket", Description: "an agent", Path: e.path}
	if err := c.check(); err != nil {
		t.Fatal(err)
	}
	b.caps[c.id()] = c
	if _, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{}`, "PT1H")); err != nil {
		t.Fatal(err)
	}
	addr := filepath.Join(socketsDir, "agent")
	if _, line := echoes(t, b, addr); line != "ping\n" {
		t.Fatalf("Before the swap: %q", line)
	}
	bus := startEcho(t, t.TempDir(), "bus")
	t.Cleanup(bus.stop)
	moved := filepath.Join(dir, "moved.sock")
	if err := os.Rename(e.path, moved); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(bus.path, e.path); err != nil {
		t.Fatal(err)
	}
	if _, line := echoes(t, b, addr); line != "" {
		t.Errorf("Spliced through a link: %q", line)
	}
	if _, err := hostsock.Dial(moved, time.Second); err != nil {
		t.Errorf("The socket itself: %v", err)
	}
	for _, path := range []string{"/proc/self/root" + moved, filepath.Join(dir, "file")} {
		_ = os.WriteFile(filepath.Join(dir, "file"), nil, 0o600)
		if conn, err := hostsock.Dial(path, time.Second); err == nil {
			conn.Close()
			t.Errorf("Connected to %s", path)
		}
	}
}

func TestInstanceNameLength(t *testing.T) {
	b, _ := testBroker(t, "allow")
	b.cfg.GrantDir = filepath.Join(t.TempDir(), strings.Repeat("g", 120))
	long, fits := strings.Repeat("x", hostsock.MaxAddrName+1), strings.Repeat("y", hostsock.MaxAddrName)
	c := testSocket(t, b)
	dir := filepath.Dir(c.glob)
	for _, n := range []string{long, fits} {
		e := startEcho(t, dir, n+".sock")
		t.Cleanup(func() { e.ln.Close() })
	}
	found, _ := c.globMatches()
	if len(found) != 1 || found[fits] == "" {
		t.Errorf("Instances %v", found)
	}
	if _, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"vm": "`+long+`"}`, "PT1H")); err == nil ||
		!strings.Contains(err.Error(), "at most 80 characters") {
		t.Errorf("A name too long: %v", err)
	}
	if _, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"vm": "`+fits+`"}`, "PT1H")); err != nil {
		t.Fatal(err)
	}
	if _, line := echoes(t, b, filepath.Join(socketsDir, "vm", fits)); line != "ping\n" {
		t.Errorf("At the longest name: %q", line)
	}
}

func TestInstanceNameBytes(t *testing.T) {
	b, f := testBroker(t, "allow")
	wide := strings.Repeat("é", 60)
	c := testSocket(t, b)
	// The name is a directory, as no socket can be bound under a file name that long
	dir := t.TempDir()
	c.glob = filepath.Join(dir, "*", "agent.sock")
	e := startEcho(t, dir, wide+"/agent.sock")
	t.Cleanup(func() { e.ln.Close() })
	if found, _ := c.globMatches(); found[wide] != "" {
		t.Errorf("Instances %v", found)
	}
	_, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"vm": "`+wide+`"}`, "PT1H"))
	if refusalOf(err) != refInstance || f.count() != 0 {
		t.Errorf("A name of %d bytes: %v, asked %d times", len(wide), err, f.count())
	}
}

func TestSyncRacesGrant(t *testing.T) {
	b, _ := testBroker(t, "allow")
	c := testSocket(t, b)
	looked, release := make(chan struct{}), make(chan struct{})
	first := true
	globbed = func() {
		if first {
			first = false
			close(looked)
			select {
			case <-release:
			case <-time.After(time.Second):
			}
		}
	}
	t.Cleanup(func() { globbed = func() {} })
	synced := make(chan struct{})
	go func() { b.syncSockets(c); close(synced) }()
	<-looked
	e := startEcho(t, filepath.Dir(c.glob), "a.sock")
	t.Cleanup(e.stop)
	c.listMu.Lock()
	c.listedAt = time.Time{}
	c.listMu.Unlock()
	if _, err := b.request(peerAt(t, os.Getpid()), req(c.id(), `{"vm": "a"}`, "PT1H")); err != nil {
		t.Fatal(err)
	}
	close(release)
	<-synced
	if _, line := echoes(t, b, filepath.Join(socketsDir, "vm", "a")); line != "ping\n" {
		t.Errorf("The grant's address after the earlier sync: %q", line)
	}
}
