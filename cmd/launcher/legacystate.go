package main

import (
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"
)

// Run in the app unit before creating the state directory, while the sandbox is stopped.
func legacyState(cfg *config) error {
	if err := moveLegacyState(cfg); err != nil {
		return err
	}
	removeLegacyScratchpad(cfg)
	return nil
}

// Files owned by a subordinate UID can prevent cleanup. The sandbox can start without it.
func removeLegacyScratchpad(cfg *config) {
	old := filepath.Join(cfg.StateDir, "tmp-scratchpad")
	if _, err := os.Lstat(old); errors.Is(err, os.ErrNotExist) {
		return
	}
	makeFoldersWritable(old)
	if err := os.RemoveAll(old); err != nil {
		acknowledge(cfg.Unit, []warning{{Text: fmt.Sprintf("The launcher couldn't remove %s, which the sandbox no "+
			"longer uses: %v. Remove it by hand.", old, err)}})
		return
	}
	slog.Info("Removed the unused bind source", "path", old)
}

// Unpacked image layers may lack owner write and search bits. Change permissions through the descriptor so a
// symlink cannot redirect chmod. Removal reports any remaining errors.
func makeFoldersWritable(root string) {
	filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil || !d.IsDir() {
			return nil
		}
		fd, err := unix.Open(path, unix.O_PATH|unix.O_NOFOLLOW|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
		if err != nil {
			return nil
		}
		defer unix.Close(fd)
		var st unix.Stat_t
		if unix.Fstat(fd, &st) == nil && st.Mode&0o700 != 0o700 {
			unix.Chmod(fmt.Sprintf("/proc/self/fd/%d", fd), st.Mode&0o7777|0o700)
		}
		return nil
	})
}

// Wait for acknowledgement before the helper can issue another warning. The splash can display only one at a
// time.
func moveLegacyState(cfg *config) error {
	parent := filepath.Dir(cfg.StateDir)
	old := filepath.Join(filepath.Dir(parent), filepath.Base(cfg.StateDir))
	if old == parent {
		return nil
	}
	fi, err := os.Lstat(old)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	} else if err != nil {
		return fmt.Errorf("Looking for the state of the sandbox in %s, where it was kept before: %w", old, err)
	}
	// A native installation may own this directory. Only sandbox state has a home/ subdirectory.
	if hfi, err := os.Stat(filepath.Join(old, "home")); err != nil || !hfi.IsDir() {
		return nil
	}
	if _, err := os.Lstat(cfg.StateDir); err == nil {
		// Both paths may already refer to the same state through a compatibility symlink.
		ofi, oerr := os.Stat(old)
		nfi, nerr := os.Stat(cfg.StateDir)
		if oerr == nil && nerr == nil && os.SameFile(ofi, nfi) {
			return nil
		}
		acknowledge(cfg.Unit, []warning{{Text: fmt.Sprintf("The sandbox keeps its state in %s now. %s, where it was "+
			"kept before, exists too, so the launcher left it as it was and the sandbox starts with %s. Remove %s "+
			"once nothing in it is needed.", cfg.StateDir, old, cfg.StateDir, old)}})
		return nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("Looking for the state of the sandbox in %s: %w", cfg.StateDir, err)
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		target, err := filepath.EvalSymlinks(old)
		if err != nil {
			return fmt.Errorf("Resolving %s, where the state of the sandbox was kept before: %w", old, err)
		}
		return fmt.Errorf("The sandbox keeps its state in %s now. %s, where it was kept before, is a link to %s, "+
			"which the launcher doesn't move. Move it, then start again: mkdir -p %s && mv %s %s && rm %s",
			cfg.StateDir, old, target, shellQuote(parent), shellQuote(target), shellQuote(cfg.StateDir),
			shellQuote(old))
	}
	err = os.MkdirAll(parent, 0o700)
	if err == nil {
		err = os.Rename(old, cfg.StateDir)
	}
	if err != nil {
		// The message already includes both paths.
		var le *os.LinkError
		if errors.As(err, &le) {
			err = le.Err
		}
		return fmt.Errorf("The sandbox keeps its state in %s now, and the launcher couldn't move it there from %s: "+
			"%w. Move it, then start again: mkdir -p %s && mv %s %s", cfg.StateDir, old, err, shellQuote(parent),
			shellQuote(old), shellQuote(cfg.StateDir))
	}
	acknowledge(cfg.Unit, []warning{{Text: fmt.Sprintf("The state of the sandbox moved from %s to %s.", old,
		cfg.StateDir)}})
	return nil
}

func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}
