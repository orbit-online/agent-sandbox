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

// start is the launcher the user runs: the Permissions window, a shell in the sandbox, a re-entry into the running
// app, or the app's unit started
func start(cfg *config, cfgPath string, vars, args []string) error {
	first := ""
	if len(args) > 0 {
		first = args[0]
	}
	switch first {
	case "--permissions":
		// On the host, ahead of the running sandbox's lookup, which would hand the flag to the app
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
		// Joins the app's namespaces, its pid ns included, so Electron's single-instance lock finds the first instance
		// and checks its pid where it lives. /init is the FHS env's, which the FHS env's bwrap would otherwise run
		return enter(cfg, app, vars, append(append([]string{"/init"}, cfg.AppArgs...), args...))
	}
	return startUnit(cfg, cfgPath, vars, args)
}

// shell runs a login shell where the app runs, so it gets the Code tab's environment, starting the app first if need
// be. The .desktop file's terminal action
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
	// The terminal's. Ghostty points TERMINFO at its own entry, which the sandbox's store lacks: xterm-256color then
	for _, v := range []string{"TERM", "TERMINFO", "COLORTERM"} {
		if val := os.Getenv(v); val != "" {
			vars = append(vars, v+"="+val)
		}
	}
	return enter(cfg, app, vars, []string{"/bin/sh", "-c",
		`[ -z "${TERMINFO-}" ] || [ -d "$TERMINFO" ] || { TERM=xterm-256color; unset TERMINFO; }; exec "$SHELL" -l`})
}

// runningApp finds the app's main process (sandbox.AppPid) in the running sandbox, waiting up to tries seconds for it.
// running is false when no sandbox runs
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

// enter joins the app's cgroup, then its namespaces, as cmd with the sandbox's environment. It stays the caller's
// child, on its terminal, in the sandbox's cgroup namespace's subtree, so systemd-run --user --scope works there. Not nsenter -a: that also
// joins the time ns, still the host's, which needs CAP_SYS_ADMIN in the init userns. no_new_privs first, on the host,
// as bwrap sets it for everything inside: nsenter holds every capability in U2 until it execs a path the sandbox
// controls, whose file capabilities would otherwise count. With --preserve-credentials and without --keep-caps that
// exec leaves it none (nix/checks/execsites keeps the options so).
// What the sandbox gets of the caller: vars for an environment, its standard streams, and with a terminal there its
// session, where bwrap gives the app one of its own. A shell with the caller's terminal as its controlling one could
// push input into it for the caller's shell to read after (TIOCSTI, CVE-2017-5226 in bwrap): the kernel refuses that
// without CAP_SYS_ADMIN unless dev.tty.legacy_tiocsti is on, and NixOS builds its kernels with it off, which vm-launch
// checks ("--shell on a terminal"). Nothing else: no other descriptor the caller left open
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

// closeInherited marks every descriptor past the standard streams close-on-exec, ours and what the caller left open
// (a shell's 3<file, a launcher's leak): none goes on to the sandbox
func closeInherited() error {
	if err := unix.CloseRange(3, math.MaxUint32, unix.CLOSE_RANGE_CLOEXEC); err != nil {
		return fmt.Errorf("Close the caller's descriptors: %w", err)
	}
	return nil
}

// joinCgroup moves the launcher into the app's cgroup, sandbox/app/ in the app's unit (layOutCgroups, bwrap.go), on
// the host's cgroup2 by the path systemd names: the re-entry then ends with the unit, as everything in the sandbox
// does. The sandbox writes that cgroup where the host's cgroup2 has nsdelegate, so it can freeze or kill the launcher
// there, or make the write fail by removing app/: its own re-entry stopped, nothing more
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

// Variables systemd sets per unit and the shell's own, which the app's unit doesn't take from the caller
var unitOwn = []string{"INVOCATION_ID", "JOURNAL_STREAM", "SYSTEMD_EXEC_PID", "MANAGERPID", "MAINPID", "NOTIFY_SOCKET",
	"LISTEN_*", "WATCHDOG_*", "MEMORY_PRESSURE_*", "TRIGGER_*", "MONITOR_*", "EXIT_*", "SERVICE_RESULT", "PIDFILE",
	"SHLVL", "PWD", "OLDPWD", "_"}

// startUnit starts the app's unit, supervise, with the caller's environment, not only the user manager's, and the
// sandbox's the wrapper expanded from it. The unit outlives the caller's terminal or the desktop's app scope. Its cgroup is
// delegated, so the sandbox can run jobs in cgroups of their own (its systemd --user); its processes start in supervisor/, the
// cgroup root holds none. With Delegate=, OOMPolicy= defaults to continue: an OOM kill below it ends the process the
// kernel picked, not the unit. Type=notify: systemd-run returns once supervise says the app is up or why it isn't,
// which it leaves in the result file first. No start timeout: a store sync may take a while, and a warning holds the
// start until the user goes on (warn.go)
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
	// The sandbox's environment for the unit's supervise, which deletes it once read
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
	// The app asking to be started again: supervise exits with its status once the app was up, and systemd starts the
	// unit again after ExecStopPost=, the whole sandbox anew (relaunch.go)
	if cfg.Relaunch > 0 {
		argv = append(argv, "-p", "RestartForceExitStatus="+strconv.Itoa(cfg.Relaunch))
	}
	// The sandbox's network ends with the unit, however it ends: the pins and registration of its netkit pair, and the
	// pair while the kernel still tears the netns down (sandbox-uplink removes them too, but only once the pair is gone)
	if cfg.Network && cfg.Tools.WrapperDir != "" {
		down := "ExecStopPost=-" + filepath.Join(cfg.Tools.WrapperDir, "netns-netkit") + " down --name=" + cfg.Sandbox
		argv = append(argv, "-p", down)
	}
	// The stop hooks of sandbox-hooks, likewise
	if cfg.Hooks && cfg.Tools.WrapperDir != "" {
		stop := "ExecStopPost=-" + filepath.Join(cfg.Tools.WrapperDir, "sandbox-hooks") + " stop --name=" + cfg.Sandbox
		argv = append(argv, "-p", stop)
	}
	for _, kv := range os.Environ() {
		if !unitOwnVar(strings.SplitN(kv, "=", 2)[0]) {
			argv = append(argv, "--setenv="+kv)
		}
	}
	argv = append(append(argv, "--"), journal.Wrap(cfg.Tools.SystemdCat, cfg.Journal, progName(cfg),
		append([]string{self, "supervise", "--config=" + cfgPath, "--vars-file=" + varsFile, "--"}, args...)...)...)
	cmd := exec.Command(argv[0], argv[1:]...)
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	// Ctrl-C, or the terminal going away, while the app starts stops its unit: the whole start, as the splash's Abort
	// does. Once it's up, this has returned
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

// activateUnit brings the splash of the app's unit to the front when the unit runs without a sandbox: it starts, or it
// shows why the start failed or the app ended. The caller's activation token goes to supervise in a file, which
// SIGUSR1 tells it to read. Without one, as from a terminal, it says so instead. running is false when the unit
// doesn't run, or systemctl fails and systemd-run will say what's wrong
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

// activationFile is where start leaves its activation token for supervise, next to the result file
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

// resultFile is where supervise leaves why the app didn't start, for startUnit to tell the caller: in runtimeDir, which
// no sandbox reaches. The same goes for the unit's environment (.vars), the activation token (.activate) and the
// warnings' socket (.warn) next to it
func resultFile(cfg *config) string {
	return filepath.Join(runtimeDir(), cfg.Unit+".error")
}
