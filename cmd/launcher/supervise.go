package main

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/coreos/go-systemd/v22/daemon"
	"github.com/godbus/dbus/v5"

	"github.com/orbit-online/agent-sandbox/internal/journal"
)

func supervise(cfg *config, vars, args []string) error {
	// First: SIGUSR1 ends the process until it is caught
	usr1 := make(chan os.Signal, 1)
	signal.Notify(usr1, syscall.SIGUSR1)
	defer signal.Stop(usr1)
	var shown atomic.Pointer[splash]
	began := time.Now()
	sp := showSplash(cfg)
	shown.Store(sp)
	warns := listenWarnings(cfg, sp)
	defer warns.close()
	p := newProgress(sp, began, history(cfg))
	p.app = cfg.App
	onEntry := func(e entry) {
		if m := marker(cfg, e); m != "" {
			p.mark(m, e.at)
		}
	}
	stopFollow := followHost(cfg, began, onEntry)
	ticks := time.NewTicker(100 * time.Millisecond)
	stopTicks := make(chan struct{})
	go func() {
		for {
			select {
			case <-ticks.C:
				p.tick()
			case <-stopTicks:
				return
			}
		}
	}()
	var stopOnce sync.Once
	stop := func() {
		stopOnce.Do(func() {
			ticks.Stop()
			close(stopTicks)
			stopFollow()
		})
	}
	defer stop()
	go func() {
		for range usr1 {
			activate(cfg, shown.Load())
		}
	}()
	conn, err := dbus.ConnectSessionBus()
	if err != nil {
		slog.Warn("No session bus", "err", err)
	} else {
		defer conn.Close()
		if s, err := readScheme(conn); err == nil {
			sp.dark(s == 1)
		}
	}
	dns := newDNS(cfg)
	prepared := make(chan error, 1)
	go func() { prepared <- prepare(cfg, p, dns) }()
	select {
	case err := <-prepared:
		if err != nil {
			stop()
			return failStart(cfg, sp, err.Error(), began, &tail{max: tailMax})
		}
	case <-sp.aborted:
		// What prepare still runs ends with the unit; a store sync cut off goes on at the next start
		return abortStart(cfg, sp, nil)
	}
	dns.follow()
	if conn != nil {
		if err := watchScheme(conn, func(s uint32) {
			sp.dark(s == 1)
			if err := applyScheme(cfg, strconv.Itoa(int(s))); err != nil {
				slog.Warn("GTK theme", "err", err)
			}
		}); err != nil {
			slog.Warn("No colour scheme from the portal", "err", err)
		}
	}

	p.mark(stepPrepared, time.Now())
	cmd := exec.Command(cfg.NixpakLauncher, append(slices.Clone(cfg.AppArgs), args...)...)
	// nixpak's sloth.env panics on unset variables, so it gets the sandbox's environment the wrapper filtered
	cmd.Env = vars
	tail := &tail{max: tailMax}
	ready := make(chan struct{})
	var once sync.Once
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		return err
	}
	if err := cmd.Start(); err != nil {
		stop()
		return failStart(cfg, sp, fmt.Sprintf("Start nixpak's launcher: %v", err), began, tail)
	}
	out, endLog := appLog(cfg)
	defer endLog()
	var pumps sync.WaitGroup
	pumps.Add(2)
	go func() {
		defer pumps.Done()
		pump(stdout, out, tail, func(line string) {
			if line == cfg.Ready {
				once.Do(func() { close(ready) })
			}
		})
	}()
	go func() {
		defer pumps.Done()
		pump(stderr, out, tail, nil)
	}()
	exited := make(chan struct{})
	go func() {
		pumps.Wait()
		close(exited)
	}()
	select {
	case <-ready:
		p.mark(stepReady, time.Now())
		sp.close()
		daemon.SdNotify(false, daemon.SdNotifyReady)
		// journald wakes a follower on a timer, so the last markers may not have reached it: they're in the files
		stop()
		readHost(cfg, began, onEntry)
		p.started()
	case <-exited:
		stop()
	case <-sp.aborted:
		return abortStart(cfg, sp, cmd)
	}
	<-exited
	err = cmd.Wait()
	var exit *exec.ExitError
	if err == nil {
		return nil
	}
	if !errors.As(err, &exit) {
		return err
	}
	code := exit.ExitCode()
	select {
	case <-ready:
		if relaunching(cfg, code) {
			slog.Info("The app asked to be started again")
			return exitError(code)
		}
		slog.Error("The app ended", "status", exit)
		failed := showSplash(cfg)
		shown.Store(failed)
		var host, app string
		if failed.up() {
			host, app = failureLogs(cfg, began, tail)
		}
		failed.fail(fmt.Sprintf("%s ended with an error (%s).", cfg.App, exit), host, app)
	default:
		failStart(cfg, sp, fmt.Sprintf("The app didn't start (%s).", exit), began, tail)
	}
	// Not the relaunch status before the app was up, which would start the unit again on a failed start
	if code <= 0 || relaunching(cfg, code) {
		code = 1
	}
	return exitError(code)
}

// A refusal here reaches the caller, before nixpak's launcher runs
func prepare(cfg *config, p *progress, dns *dns) error {
	if err := legacyState(cfg); err != nil {
		return err
	}
	// The sandbox can write its home and plant links there, so the files in it are written confined, by cfg.State.
	// These directories are bind sources, on paths it can't write
	for _, d := range cfg.HomeDirs {
		if err := os.MkdirAll(d, 0o755); err != nil {
			return err
		}
	}
	state := exec.Command(cfg.State, append(append([]string{}, cfg.HomeDirs...), "--", "home")...)
	out, err := state.CombinedOutput()
	if err != nil {
		return fmt.Errorf("Prepare the sandbox's home: %w: %s", err, out)
	}
	// What it went on without, such as a config of the app it couldn't merge
	if len(bytes.TrimSpace(out)) > 0 {
		slog.Warn("Prepare the sandbox's home", "output", strings.TrimSpace(string(out)))
	}
	// The DNS of the host unread is no reason to fail the start: follow reads it again
	if err := dns.update(); errors.Is(err, errUnread) {
		slog.Warn("DNS", "err", err)
	} else if err != nil {
		return err
	}
	err = syncStore(cfg, p.copying)
	p.copied()
	if err != nil {
		return err
	}
	// nixpak binds the closure from the host store, where a GC would empty it under the running sandbox once a rebuild
	// dropped its generation. The root goes with the runtime dir at logout, or the next launch replaces it
	runtime := runtimeDir()
	if err := os.MkdirAll(runtime, 0o700); err != nil {
		return err
	}
	root := exec.Command(cfg.Tools.NixStore, "--add-root", filepath.Join(runtime, cfg.StoreRootsLink), "--realise",
		cfg.StoreRoots)
	if out, err := root.CombinedOutput(); err != nil {
		return fmt.Errorf("Root the sandbox closure: %w: %s", err, out)
	}
	if err := writeIdentity(cfg.Etc, cfg.Shell, cfg.User); err != nil {
		return err
	}
	if err := prepareBinds(cfg.Binds); err != nil {
		return err
	}
	if p := cfg.Permissions; p != nil {
		// It finds the sandbox once that runs
		if err := os.MkdirAll(filepath.Join(runtime, p.Dir), 0o700); err != nil {
			return err
		}
		if exec.Command(cfg.Tools.Systemctl, "--user", "-q", "is-active", p.Unit).Run() != nil {
			// ExecStopPost ends its grants however it stops, a crash included: service units are bound to it, folder
			// grants are detached. It fails when it finds no sandbox within a minute, and the start limit ends the
			// restarts then
			args := append([]string{"--user", "--quiet", "--collect", "--unit=" + p.Unit, "--slice=" + cfg.Slice,
				"-p", "Restart=on-failure", "-p", "StartLimitIntervalSec=10min", "-p", "StartLimitBurst=3",
				"-p", "ExecStopPost=" + p.Broker + " cleanup " + p.Config, "--"},
				journal.Wrap(cfg.Tools.SystemdCat, cfg.Journal, "permissions-broker", p.Broker, "serve", p.Config)...)
			out, err := exec.Command(cfg.Tools.SystemdRun, args...).CombinedOutput()
			if err != nil {
				return fmt.Errorf("Start the permissions broker: %w: %s", err, out)
			}
		}
	}
	return nil
}

// An abort shows at least abortShown, so the click is seen to do something
const (
	abortShown = time.Second
	abortGrace = 5 * time.Second
)

// Waits for the process of nixpak's launcher, not its output: what it started may hold that until the unit ends,
// which exiting brings, with the rest of its cgroup
func abortStart(cfg *config, sp *splash, cmd *exec.Cmd) error {
	shown := time.After(abortShown)
	slog.Info("Startup aborted from the splash")
	if cmd != nil {
		done := make(chan struct{})
		go func() {
			cmd.Wait()
			close(done)
		}()
		cmd.Process.Signal(syscall.SIGTERM)
		select {
		case <-done:
		case <-time.After(abortGrace):
			cmd.Process.Kill()
			<-done
		}
	}
	<-shown
	if err := os.WriteFile(resultFile(cfg), []byte("Startup aborted\n"), 0o600); err != nil {
		slog.Error("Write the result file", "err", err)
	}
	daemon.SdNotify(false, daemon.SdNotifyReady)
	sp.close()
	return exitError(1)
}

func failStart(cfg *config, sp *splash, msg string, began time.Time, pumped *tail) error {
	fmt.Fprintf(os.Stderr, "%s: %s\n", progName(cfg), msg)
	// Before systemd hears the start ended: a launch then finds the unit running only while the window shows it. The
	// host side's warnings say why, a refused attach among them
	host, app := failureLogs(cfg, began, pumped)
	result := msg
	if host != "" {
		result += "\n" + host
	}
	if err := os.WriteFile(resultFile(cfg), []byte(result+"\n"), 0o600); err != nil {
		slog.Error("Write the result file", "err", err)
	}
	daemon.SdNotify(false, daemon.SdNotifyReady)
	sp.fail(msg, host, app)
	return exitError(1)
}

func activate(cfg *config, sp *splash) {
	token, err := os.ReadFile(activationFile(cfg))
	os.Remove(activationFile(cfg))
	if err != nil || len(token) == 0 {
		slog.Warn("Asked to bring the splash to the front without a token", "err", err)
		return
	}
	sp.send(splashState{Activate: string(token)})
}

// The output of nixpak's launcher, the app's among it, goes to the journal of the sandbox, which the app can write to
// anyway: a flood of it can't push the entries of the host side out of theirs, and no reader takes it for lines of
// the launcher (models/journal.als, S15). Without a journal it goes nowhere: stderr is the host side
func appLog(cfg *config) (w io.Writer, end func()) {
	if cfg.JournalInside {
		l := &sandboxLog{dial: func() (net.Conn, error) { return dialSandboxLog(cfg.AppID, progName(cfg)) }}
		return l, l.close
	}
	if cfg.SandboxJournal == "" {
		return io.Discard, func() {}
	}
	w, end, err := journal.Cat(cfg.Tools.SystemdCat, cfg.SandboxJournal, progName(cfg))
	if err != nil {
		slog.Warn("The app's output goes to the launcher's journal", "err", err)
		return os.Stderr, func() {}
	}
	return w, end
}

func pump(r io.Reader, w io.Writer, tail *tail, line func(string)) {
	s := bufio.NewScanner(r)
	s.Buffer(make([]byte, 64<<10), 1<<20)
	for s.Scan() {
		t := s.Text()
		fmt.Fprintln(w, t)
		tail.add(t)
		if line != nil {
			line(t)
		}
	}
	// A line past the buffer: the rest still goes through, unsplit
	io.Copy(w, r)
}

const tailMax = 64 << 10

type tail struct {
	mu    sync.Mutex
	max   int
	lines []string
	size  int
}

func (t *tail) add(line string) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.lines = append(t.lines, line)
	t.size += len(line) + 1
	for t.size > t.max && len(t.lines) > 1 {
		t.size -= len(t.lines[0]) + 1
		t.lines = t.lines[1:]
	}
}

func (t *tail) String() string {
	t.mu.Lock()
	defer t.mu.Unlock()
	return strings.Join(t.lines, "\n")
}
