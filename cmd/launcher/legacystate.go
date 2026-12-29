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

// legacyState is the overlay for the state of an older layout, removed with this file and its one call in prepare().
// It runs before anything makes the new state dir, in the app unit, so no instance of the sandbox runs
func legacyState(cfg *config) error {
	if err := moveLegacyState(cfg); err != nil {
		return err
	}
	removeLegacyScratchpad(cfg)
	return nil
}

// What the sandbox made there under a subuid may not be the user's to remove, so a failure warns and the start goes on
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

// makeFoldersWritable gives the folders of the tree the write and search bits of the owner, as unpacked image layers
// lack them. A folder is opened without following links and changed through the descriptor, so a link is never
// followed. Failures are left to the removal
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

// moveLegacyState moves the state that used to be at $XDG_DATA_HOME/<sandbox>. The warning holds the start as those
// of the helper do: one sent without waiting could still be up when theirs arrive, and the splash shows one at a time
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
	// Anything else there, such as the folder of an app outside a sandbox, isn't the launcher's
	if hfi, err := os.Stat(filepath.Join(old, "home")); err != nil || !hfi.IsDir() {
		return nil
	}
	if _, err := os.Lstat(cfg.StateDir); err == nil {
		// A link the user left for other tools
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
		// Its paths are in the message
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
