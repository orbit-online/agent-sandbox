package main

import (
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
)

// The app asking to be started again exits with the relaunch status. Started again inside the sandbox, it couldn't
// take its pid back, which the re-entries find it by and the D-Bus name of its tray item holds, so the whole unit
// starts again (RestartForceExitStatus=), with the same command line. A relaunch drops the arguments of the caller: a
// link the app started with would open again
func superviseOnce(cfg *config, varsFile string, vars, args []string) error {
	if relaunched(cfg) {
		slog.Info("Starting the app again, as it asked")
		args = nil
	}
	return keepForRelaunch(cfg, varsFile, vars, supervise(cfg, vars, args))
}

func relaunchFile(cfg *config) string {
	return filepath.Join(runtimeDir(), cfg.Unit+".relaunch")
}

func relaunching(cfg *config, code int) bool {
	return cfg.Relaunch > 0 && code == cfg.Relaunch
}

func relaunched(cfg *config) bool {
	return os.Remove(relaunchFile(cfg)) == nil
}

// readVars deleted the vars file, which the next run needs to start nixpak's launcher: without it, the unit fails
// instead
func keepForRelaunch(cfg *config, varsFile string, vars []string, err error) error {
	var exit exitError
	if !errors.As(err, &exit) || !relaunching(cfg, int(exit)) {
		return err
	}
	if varsFile == "" {
		slog.Error("Can't start the app again: no vars file to leave the sandbox's environment in")
		return exitError(1)
	}
	if err := os.WriteFile(varsFile, []byte(strings.Join(vars, "\x00")), 0o600); err != nil {
		slog.Error("Can't start the app again", "err", err)
		return exitError(1)
	}
	if err := os.WriteFile(relaunchFile(cfg), nil, 0o600); err != nil {
		slog.Warn("The app starts again with the caller's arguments", "err", err)
	}
	return err
}
