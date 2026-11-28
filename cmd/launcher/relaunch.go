package main

import (
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
)

// The app asking to be started again (Claude Desktop's app.relaunch, which patch-asar.sh hooks) exits with the
// config's relaunch status. Started again inside the sandbox, it couldn't take the app's pid back, which the
// re-entries find it by and the tray's D-Bus name holds (app-pid.sh), so the whole sandbox goes down and up again:
// supervise exits with that status once the app was up, and the unit's RestartForceExitStatus= (enter.go) has systemd
// start it again after ExecStopPost=, with the same command line. What that run needs, supervise leaves for it here:
// the sandbox's environment in the vars file, which readVars deleted, and a marker that drops the caller's arguments,
// which a link the sandbox started with would open again

// superviseOnce is one run of the unit: a relaunch without the caller's arguments, and what the next run needs left
// when the app asks for one
func superviseOnce(cfg *config, varsFile string, vars, args []string) error {
	if relaunched(cfg) {
		slog.Info("Starting the app again, as it asked")
		args = nil
	}
	return keepForRelaunch(cfg, varsFile, vars, supervise(cfg, vars, args))
}

// relaunchFile marks that the next supervise of the unit is a relaunch, in the host's runtime dir, out of the sandbox's reach
func relaunchFile(cfg *config) string {
	return filepath.Join(runtimeDir(), cfg.Unit+".relaunch")
}

// relaunching is whether the app's status asks to be started again
func relaunching(cfg *config, code int) bool {
	return cfg.Relaunch > 0 && code == cfg.Relaunch
}

// relaunched is whether this run is a relaunch, taking its marker
func relaunched(cfg *config) bool {
	return os.Remove(relaunchFile(cfg)) == nil
}

// keepForRelaunch passes supervise's error on, and with the relaunch status leaves the vars file and the marker for
// the run systemd starts next. Without the vars file that run couldn't start nixpak's launcher, so it ends the unit
// with a failure instead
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
