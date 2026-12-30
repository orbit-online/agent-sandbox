package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mounts"
	"golang.org/x/sys/unix"
)

func makeMountpoint(grantDir, name string, dir bool) error {
	dfd, err := unix.Open(grantDir, unix.O_PATH|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return fmt.Errorf("Opening the grant directory: %w", err)
	}
	defer unix.Close(dfd)
	if dir {
		return unix.Mkdirat(dfd, name, 0o700)
	}
	fd, err := unix.Openat(dfd, name, unix.O_CREAT|unix.O_EXCL|unix.O_WRONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return err
	}
	return unix.Close(fd)
}

func removeMountpoint(grantDir, name string) {
	dfd, err := unix.Open(grantDir, unix.O_PATH|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return
	}
	defer unix.Close(dfd)
	if unix.Unlinkat(dfd, name, unix.AT_REMOVEDIR) != nil {
		_ = unix.Unlinkat(dfd, name, 0)
	}
}

// The last name as it is, as the clone takes it; where the two differ, the mount fails
func isDir(path string) bool {
	var st unix.Stat_t
	return unix.Lstat(path, &st) == nil && st.Mode&unix.S_IFMT == unix.S_IFDIR
}

type attachSource struct {
	root, rel string
	ro        bool
}

func (s attachSource) path() string { return filepath.Join(s.root, s.rel) }

func (b *broker) resolveAttach(c *capability, params json.RawMessage) (attachSource, error) {
	path, ro := folderOf(params)
	root, rel, err := mounts.CheckSource(c.Sources, b.cfg.Rule, path, ro)
	if err != nil {
		return attachSource{}, err
	}
	return attachSource{root: root, rel: rel, ro: ro}, nil
}

func describeAttach(summary string, src attachSource) string {
	access := "read-write"
	if src.ro {
		access = "read-only"
	}
	return fmt.Sprintf("%s: %q, %s", summary, src.path(), access)
}

func (b *broker) attachGrant(g *grant) error {
	src, err := b.resolveAttach(g.cap, g.Params)
	if err != nil {
		return err
	}
	if err := makeMountpoint(b.cfg.GrantDir, g.ID, isDir(src.path())); err != nil {
		return fmt.Errorf("Creating the mountpoint: %w", err)
	}
	dir, err := grantDirOf(b.cfg)
	if err != nil {
		removeMountpoint(b.cfg.GrantDir, g.ID)
		return err
	}
	g.Path = filepath.Join(b.cfg.SandboxGrantDir, g.ID)
	b.attachMu.Lock()
	defer b.attachMu.Unlock()
	tree, source, err := mounts.Attach(b.sb, src.root, src.rel, src.ro, dir, g.ID)
	if err != nil {
		removeMountpoint(b.cfg.GrantDir, g.ID)
		return err
	}
	g.Source = source
	// Without it no holder of the grant is found after the detach
	if g.mnt, err = mounts.GrantMountOf(b.sb, tree); err != nil {
		tree.Close()
		if err := mounts.Detach(b.sb, dir, g.ID); err != nil {
			slog.Warn("Detach", "grant", g.ID, "err", err)
		}
		removeMountpoint(b.cfg.GrantDir, g.ID)
		return err
	}
	return nil
}

// The scan comes after the detach: the sandbox picks what it costs, so it mustn't hold the detach up
func (b *broker) detachGrant(g *grant) {
	if g.mnt == nil {
		// Never attached
		return
	}
	defer g.mnt.Close()
	if !b.sb.alive() {
		// Its mounts went with the sandbox
		removeMountpoint(b.cfg.GrantDir, g.ID)
		return
	}
	dir, err := grantDirOf(b.cfg)
	if err == nil {
		err = mounts.Detach(b.sb, dir, g.ID)
	}
	if err != nil {
		slog.Warn("Detach", "grant", g.ID, "err", err)
	}
	removeMountpoint(b.cfg.GrantDir, g.ID)
	b.attachMu.Lock()
	g.Holders = mounts.HoldersAfter(b.sb, g.mnt)
	b.attachMu.Unlock()
	if len(g.Holders) > 0 {
		slog.Info("Still held", "grant", g.ID, "holders", g.Holders)
	}
}

// If the sandbox has exited, sb is nil and its mounts are already gone.
func cleanup(cfg config, sb *sandbox, clk clock) {
	stopAllCalls(cfg.Sandbox)
	removeLocks(cfg.Sandbox)
	// Removing the mountpoints below ends their mounts too; this is in case that fails
	if dir, err := grantDirOf(cfg); err == nil && sb != nil && mounts.IsShared(sb, cfg.SandboxGrantDir) {
		if err := mounts.DetachBelow(sb, dir); err != nil {
			slog.Warn("Detach leftover grants", "err", err)
		}
	}
	_ = os.RemoveAll(filepath.Join(cfg.GrantDir, socketsDir))
	entries, _ := os.ReadDir(cfg.GrantDir)
	for _, e := range entries {
		if e.Name() != "request.sock" {
			removeMountpoint(cfg.GrantDir, e.Name())
		}
	}
	revokePorts(cfg, sb, clk)
}

type attachKind struct{ baseKind }

func (attachKind) usable(b *broker) error {
	b.mu.Lock()
	shared := b.shared
	b.mu.Unlock()
	if !shared {
		return errors.New("Folder and device grants need the sandbox's grant directory shared, which " +
			"failed when it started: restart the app")
	}
	return nil
}

// Checked before asking, and again at the mount: what is mounted is what is at the path then
func (attachKind) describe(b *broker, c *capability, params json.RawMessage) (string, error) {
	src, err := b.resolveAttach(c, params)
	if err != nil {
		return "", err
	}
	return describeAttach(c.describe(params), src), nil
}

func (attachKind) live(b *broker, g *grant) error { return b.attachGrant(g) }

func (attachKind) end(b *broker, g *grant, why string) {
	b.detachGrant(g)
	b.recordHeld(g, why)
}

func grantDirOf(cfg config) (mounts.GrantDir, error) {
	return mounts.GrantDirOf(cfg.GrantDir, cfg.SandboxGrantDir)
}
