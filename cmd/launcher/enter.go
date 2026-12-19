package main

import (
	"errors"
	"fmt"
	"math"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/sandbox"

	"github.com/orbit-online/agent-sandbox/internal/journal"
)

func start(cfg *config, cfgPath string, vars, args []string) error {
	first := ""
	if len(args) > 0 {
		first = args[0]
	}
	switch first {
	case "--permissions":
		// Ahead of the lookup of a running sandbox, which would hand the flag to the app
		if cfg.Permissions == nil {
			return errors.New("This launcher has no permissions broker")
		}
		argv := make([]string, len(cfg.Permissions.Window))
		for i, a := range cfg.Permissions.Window {
			argv[i] = os.ExpandEnv(a)
		}
		return syscall.Exec(argv[0], argv, os.Environ())
	case "--shell":
		return shell(cfg, cfgPath, vars)
	}
	if app, running, err := runningApp(cfg, 30); running {
		if err != nil {
			return err
		}
		// In the pid namespace of the app, so the single-instance lock of Electron finds the first instance by its pid.
		// /init is the FHS env's, which its bwrap would otherwise run
		return enter(cfg, app, vars, append(append([]string{"/init"}, cfg.AppArgs...), args...))
	}
	return startUnit(cfg, cfgPath, vars, args)
}

func shell(cfg *config, cfgPath string, vars []string) error {
	app, running, err := runningApp(cfg, 30)
	if !running {
		fmt.Println("Starting " + cfg.App)
		if err := startUnit(cfg, cfgPath, vars, nil); err != nil {
			return err
		}
		app, _, err = runningApp(cfg, 30)
	}
	if err != nil {
		return err
	}
	// Ghostty points TERMINFO at its own entry, which the store of the sandbox lacks: the shell falls back to
	// xterm-256color then
	for _, v := range []string{"TERM", "TERMINFO", "COLORTERM"} {
		if val := os.Getenv(v); val != "" {
			vars = append(vars, v+"="+val)
		}
	}
	return enter(cfg, app, vars, []string{"/bin/sh", "-c",
		`[ -z "${TERMINFO-}" ] || [ -d "$TERMINFO" ] || { TERM=xterm-256color; unset TERMINFO; }; exec "$SHELL" -l`})
}

func runningApp(cfg *config, tries int) (app int, running bool, err error) {
	runtime := os.Getenv("XDG_RUNTIME_DIR")
	for i := range tries {
		pid, fd, ferr := sandbox.Find(runtime, cfg.AppID)
		if ferr != nil {
			if i == 0 {
				return 0, false, nil
			}
		} else {
			app, err = sandbox.AppPid(pid, cfg.AppPid)
			unix.Close(fd)
			if err == nil || errors.Is(err, sandbox.ErrAmbiguous) {
				return app, true, err
			}
		}
		time.Sleep(time.Second)
	}
	if err == nil {
		err = errors.New("The running sandbox has no app")
	}
	return 0, true, err
}

// No nsenter -a: joining the time namespace, still the host's, needs CAP_SYS_ADMIN in the init userns.
// no_new_privs goes first, on the host: until nsenter execs a path the sandbox controls, it holds every capability in
// U2, and the file capabilities of that path would count. --preserve-credentials without --keep-caps leaves it none
// after the exec.
// cmd stays in the session of the caller, where bwrap gives the app one of its own. A shell with the terminal of the
// caller as its controlling one could push input into it for the caller's shell to read after (TIOCSTI,
// CVE-2017-5226): the kernel refuses that without CAP_SYS_ADMIN while dev.tty.legacy_tiocsti is off, as NixOS builds
// its kernels
func enter(cfg *config, app int, vars, cmd []string) error {
	if err := joinCgroup(cfg); err != nil {
		return err
	}
	if err := closeInherited(); err != nil {
		return err
	}
	env := append(vars, "DBUS_SESSION_BUS_ADDRESS=unix:path="+os.Getenv("XDG_RUNTIME_DIR")+"/nixpak-bus")
	argv := append([]string{cfg.Tools.Setpriv, "--no-new-privs", cfg.Tools.Nsenter, "-U", "-m", "-p", "-n", "-i", "-u",
		"-C", "-r", "-w", "--preserve-credentials", "-t", strconv.Itoa(app)}, cmd...)
	return syscall.Exec(argv[0], argv, env)
}

func closeInherited() error {
	if err := unix.CloseRange(3, math.MaxUint32, unix.CLOSE_RANGE_CLOEXEC); err != nil {
		return fmt.Errorf("Close the caller's descriptors: %w", err)
	}
	return nil
}

// In sandbox/app/ the re-entry ends with the unit, as everything in the sandbox does, and systemd-run --user --scope
// works inside. The sandbox writes that cgroup where the cgroup2 of the host has nsdelegate, so it can freeze or kill
// the launcher there, or make the write fail by removing app/: its own re-entry stopped, nothing more
func joinCgroup(cfg *config) error {
	out, err := exec.Command(cfg.Tools.Systemctl, "--user", "show", "-P", "ControlGroup", cfg.Unit).Output()
	cg := strings.TrimSpace(string(out))
	if err == nil && cg != "" {
		err = os.WriteFile(filepath.Join("/sys/fs/cgroup", cg, "sandbox/app/cgroup.procs"), []byte(strconv.Itoa(os.Getpid())), 0)
	}
	if err != nil || cg == "" {
		return fmt.Errorf("The running sandbox isn't in %s's cgroups: quit the app and start it again", cfg.Unit)
	}
	return nil
}

// Set by systemd per unit, or the shell's own
var unitOwn = []string{"INVOCATION_ID", "JOURNAL_STREAM", "SYSTEMD_EXEC_PID", "MANAGERPID", "MAINPID", "NOTIFY_SOCKET",
	"LISTEN_*", "WATCHDOG_*", "MEMORY_PRESSURE_*", "TRIGGER_*", "MONITOR_*", "EXIT_*", "SERVICE_RESULT", "PIDFILE",
	"SHLVL", "PWD", "OLDPWD", "_"}

// With Delegate=, OOMPolicy= defaults to continue: an OOM kill below it ends the process the kernel picked, not the
// unit. No start timeout: a store sync may take a while, and a warning holds the start until the user goes on
func startUnit(cfg *config, cfgPath string, vars, args []string) error {
	result := resultFile(cfg)
	if err := os.MkdirAll(filepath.Dir(result), 0o700); err != nil {
		return err
	}
	if running, err := activateUnit(cfg); running {
		return err
	}
	if err := os.Remove(result); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	varsFile := filepath.Join(filepath.Dir(result), cfg.Unit+".vars")
	if err := os.WriteFile(varsFile, []byte(strings.Join(vars, "\x00")), 0o600); err != nil {
		return err
	}
	self, err := os.Executable()
	if err != nil {
		return err
	}
	argv := []string{cfg.Tools.SystemdRun, "--user", "--quiet", "--collect", "--unit=" + cfg.Unit, "--slice=" + cfg.Slice,
		"-p", "Delegate=yes", "-p", "DelegateSubgroup=supervisor", "-p", "Type=notify", "-p", "TimeoutStartSec=infinity"}
	if cfg.Relaunch > 0 {
		argv = append(argv, "-p", "RestartForceExitStatus="+strconv.Itoa(cfg.Relaunch))
	}
	// However the unit ends. sandbox-uplink removes the pins and the registration too, but only once the kernel tore
	// the pair down with the netns
	if cfg.Network && cfg.Tools.WrapperDir != "" {
		down := "ExecStopPost=-" + filepath.Join(cfg.Tools.WrapperDir, "netns-netkit") + " down --name=" + cfg.Sandbox
		argv = append(argv, "-p", down)
	}
	if cfg.Hooks && cfg.Tools.WrapperDir != "" {
		stop := "ExecStopPost=-" + filepath.Join(cfg.Tools.WrapperDir, "sandbox-hooks") + " stop --name=" + cfg.Sandbox
		argv = append(argv, "-p", stop)
	}
	// The user manager lacks what the caller alone has, such as XDG_ACTIVATION_TOKEN, which brings the splash to the front
	for _, kv := range os.Environ() {
		if !unitOwnVar(strings.SplitN(kv, "=", 2)[0]) {
			argv = append(argv, "--setenv="+kv)
		}
	}
	argv = append(append(argv, "--"), journal.Wrap(cfg.Tools.SystemdCat, cfg.Journal, progName(cfg),
		append([]string{self, "supervise", "--config=" + cfgPath, "--vars-file=" + varsFile, "--"}, args...)...)...)
	cmd := exec.Command(argv[0], argv[1:]...)
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	// Only while the app starts: once it is up, this has returned
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP)
	defer signal.Stop(signals)
	go func() {
		if _, ok := <-signals; ok {
			exec.Command(cfg.Tools.Systemctl, "--user", "stop", cfg.Unit).Run()
			fmt.Fprintf(os.Stderr, "%s: Startup aborted\n", progName(cfg))
			os.Exit(130)
		}
	}()
	runErr := cmd.Run()
	if msg, err := os.ReadFile(result); err == nil && len(msg) > 0 {
		fmt.Fprintf(os.Stderr, "%s: %s\n", progName(cfg), strings.TrimSpace(string(msg)))
		return exitError(1)
	}
	if runErr != nil {
		return fmt.Errorf("The app didn't start, see journalctl --namespace=%s (the launcher) and --namespace=%s (the app)",
			cfg.Journal, cfg.SandboxJournal)
	}
	return nil
}

// With no sandbox running, an active unit starts, or its splash shows why the start failed or the app ended. A
// systemctl that fails counts as not running: systemd-run will say what's wrong
func activateUnit(cfg *config) (running bool, err error) {
	out, _ := exec.Command(cfg.Tools.Systemctl, "--user", "show", "-P", "ActiveState", cfg.Unit).Output()
	switch strings.TrimSpace(string(out)) {
	case "", "inactive", "failed":
		return false, nil
	}
	token := os.Getenv("XDG_ACTIVATION_TOKEN")
	if token == "" {
		return true, errors.New("The app is starting, or its window shows why it didn't start or ended: switch to that window")
	}
	if err := os.WriteFile(activationFile(cfg), []byte(token), 0o600); err != nil {
		return true, err
	}
	if out, err := exec.Command(cfg.Tools.Systemctl, "--user", "kill", "--kill-whom=main", "--signal=SIGUSR1",
		cfg.Unit).CombinedOutput(); err != nil {
		return true, fmt.Errorf("Bring %s's window to the front: %w: %s", cfg.Unit, err, out)
	}
	return true, nil
}

func activationFile(cfg *config) string {
	return filepath.Join(filepath.Dir(resultFile(cfg)), cfg.Unit+".activate")
}

func unitOwnVar(name string) bool {
	for _, v := range unitOwn {
		if p, ok := strings.CutSuffix(v, "*"); ok && strings.HasPrefix(name, p) || v == name {
			return true
		}
	}
	return false
}

func resultFile(cfg *config) string {
	return filepath.Join(runtimeDir(), cfg.Unit+".error")
}
