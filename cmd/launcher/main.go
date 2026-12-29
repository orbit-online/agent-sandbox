package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/docopt/docopt-go"
	"github.com/orbit-online/agent-sandbox/internal/journal"
)

const usage = `launcher - Starts a launcher's sandbox, or joins the running one

Usage:
  launcher start --config=<file> [--vars-fd=<fd>] [--] [<arg>...]
  launcher supervise --config=<file> --vars-file=<file> [--] [<arg>...]
  launcher store-sync --config=<file>
  launcher theme --config=<file> [<scheme>]
  launcher bwrap --mode=<mode> --bwrap=<exe> --newuidmap=<exe> --newgidmap=<exe> [--subid-broker=<exe>]
                 [--mounts=<file>] [--permissions-broker=<exe>] [--hold=<exe>] [--net=<json>] [--hooks=<json>]
                 [--net-hooks=<json>] [--units=<json>] [--] [<arg>...]
  launcher bwrap-helper <spec>

start is the launcher on the host's PATH. A first argument --permissions opens
the Permissions window, --shell a login shell where the app runs. A running
sandbox gets the arguments through its app (claude:// URLs). Otherwise it starts
the app's unit, whose main process is supervise, and returns once the app is
up, saying why when it didn't start.

supervise prepares the sandbox's state and store, shows a splash with the
progress meanwhile, runs nixpak's launcher with the arguments, and keeps the
sandbox's GTK theme following the desktop's colour scheme. The app's first
window closes the splash and tells systemd the unit started. When the app
ends with an error, it shows the error with the app's last output.

store-sync copies the sandbox's closure into its store, theme sets its GTK theme
from the portal's colour scheme, or <scheme> (1 dark), once.

bwrap is bwrap for the sandbox, with a range of ids mapped into its user
namespace: mode subid is nixpak's bwrap on the host, with the user's
/etc/subuid range, the sandbox's cgroups and, with --net, its network, with
--hooks the start hooks of sandbox-hooks after it, with --net-hooks the
network hooks of the launcher after those; mode
parent the FHS env's inside, mapping the parent user namespace's ids as
themselves. bwrap-helper is its helper, which it starts itself.

Options:
  --config=<file>      The launcher's config, from the Home Manager module
  --vars-fd=<fd>       The sandbox's environment, NUL-separated, on this fd
  --vars-file=<file>   The same in a file, which supervise deletes once read
  --mode=<mode>        subid or parent
  --bwrap=<exe>        bwrap itself
  --newuidmap=<exe>    newuidmap (on the host the security wrapper, inside the
  --newgidmap=<exe>    subid-broker's shims), newgidmap the same
  --subid-broker=<exe>        subid-broker, for mode subid
  --mounts=<file>      The mounts subid-broker attaches where the FHS env's
                       bwrap holds its child, for mode subid
  --permissions-broker=<exe>  The permissions broker, which shares
                              /run/permissions in mode parent
  --hold=<exe>         subid-broker's sandbox-hold, for mode parent: bwrap's
                       child waits after its last mount until it answers
  --net=<json>         The network setup, from the Home Manager module, for
                       mode subid
  --hooks=<json>       The start hooks, from the Home Manager module, for mode
                       subid
  --net-hooks=<json>   The network hooks of the launcher, from the Home Manager
                       module, for mode subid
  --units=<json>       The host unit for subid-broker, from the Home Manager
                       module, for mode subid
`

type config struct {
	AppID          string            `json:"appId"`
	Sandbox        string            `json:"sandbox"` // <app>[-<launcher>]
	App            string            `json:"app"`     // The app's name for the user
	AppArgs        []string          `json:"appArgs"`
	Unit           string            `json:"unit"`
	Journal        string            `json:"journal"` // The journal namespace of the host side
	SandboxJournal string            `json:"sandboxJournal"`
	Slice          string            `json:"slice"`
	AppPid         int               `json:"appPid"`
	StateDir       string            `json:"stateDir"`
	Home           string            `json:"home"`     // The sandbox's home on the host
	Identity       map[string]string `json:"identity"` // The sources of /etc/<name> it writes, by name: machine-id, passwd, group
	Shell          string            `json:"shell"`
	User           account           `json:"user"` // The user in the sandbox
	HomeDirs       []string          `json:"homeDirs"`
	Binds          []bindSource      `json:"binds"`
	State          string            `json:"state"`    // <sandbox>-state
	NixDir         string            `json:"nixDir"`   // The source of /nix
	StoreDir       string            `json:"storeDir"` // The source of /nix/store
	StoreRoots     string            `json:"storeRoots"`
	StoreRootsLink string            `json:"storeRootsLink"`
	NixpakLauncher string            `json:"nixpakLauncher"`
	Ready          string            `json:"ready"`    // The line the app prints on stdout when its first window is ready
	Relaunch       int               `json:"relaunch"` // The status the app exits with to be started again, 0 for none
	Nameservers    []string          `json:"nameservers"`
	Network        bool              `json:"network"`
	HostOnly       bool              `json:"hostOnly"`
	Hooks          bool              `json:"hooks"` // sandbox-hooks has hooks for this sandbox
	Tools          struct {
		IP         string `json:"ip"`
		Journalctl string `json:"journalctl"`
		Nsenter    string `json:"nsenter"`
		NixStore   string `json:"nixStore"`
		Setpriv    string `json:"setpriv"`
		Systemctl  string `json:"systemctl"`
		SystemdRun string `json:"systemdRun"`
		SystemdCat string `json:"systemdCat"`
		Unshare    string `json:"unshare"`
		WrapperDir string `json:"wrapperDir"` // newuidmap, newgidmap, netns-netkit and sandbox-hooks
	} `json:"tools"`
	Permissions *struct {
		Config string   `json:"config"`
		Dir    string   `json:"dir"`
		Unit   string   `json:"unit"`
		Broker string   `json:"broker"`
		Window []string `json:"window"` // Environment variables in it are expanded
	} `json:"permissions"`
	Splash []string `json:"splash"` // Without --app-id
}

func main() {
	opts, err := docopt.ParseArgs(usage, nil, "")
	if err != nil {
		os.Exit(2)
	}
	journal.Setup()
	if opts["bwrap"] == true || opts["bwrap-helper"] == true {
		err := runTool(opts)
		if err != nil {
			slog.Error(err.Error())
		}
		endHostLog()
		if err != nil {
			os.Exit(1)
		}
		return
	}
	path, _ := opts.String("--config")
	cfg, err := loadConfig(path)
	if err == nil {
		err = run(cfg, path, opts)
	}
	if err != nil {
		var exit exitError
		if errors.As(err, &exit) {
			os.Exit(int(exit))
		}
		fmt.Fprintf(os.Stderr, "%s: %v\n", progName(cfg), err)
		os.Exit(1)
	}
}

func run(cfg *config, path string, opts docopt.Opts) error {
	args, _ := opts["<arg>"].([]string)
	switch {
	case opts["start"] == true:
		vars, err := readVars(opts)
		if err != nil {
			return err
		}
		return start(cfg, path, vars, args)
	case opts["supervise"] == true:
		vars, err := readVars(opts)
		if err != nil {
			return err
		}
		varsFile, _ := opts.String("--vars-file")
		return superviseOnce(cfg, varsFile, vars, args)
	case opts["store-sync"] == true:
		return syncStore(cfg, nil, nil)
	}
	scheme, _ := opts.String("<scheme>")
	return setTheme(cfg, scheme)
}

func runTool(opts docopt.Opts) error {
	if opts["bwrap-helper"] == true {
		spec, _ := opts.String("<spec>")
		return runHelper(spec)
	}
	o := bwrapOpts{}
	o.mode, _ = opts.String("--mode")
	o.bwrap, _ = opts.String("--bwrap")
	o.newuidmap, _ = opts.String("--newuidmap")
	o.newgidmap, _ = opts.String("--newgidmap")
	o.subidBroker, _ = opts.String("--subid-broker")
	o.mounts, _ = opts.String("--mounts")
	o.permissionsBroker, _ = opts.String("--permissions-broker")
	o.hold, _ = opts.String("--hold")
	if n, _ := opts.String("--net"); n != "" {
		o.net = &netSetup{}
		if err := json.Unmarshal([]byte(n), o.net); err != nil {
			return fmt.Errorf("--net: %w", err)
		}
	}
	if h, _ := opts.String("--hooks"); h != "" {
		o.hooks = &sandboxHooks{}
		if err := json.Unmarshal([]byte(h), o.hooks); err != nil {
			return fmt.Errorf("--hooks: %w", err)
		}
	}
	if h, _ := opts.String("--net-hooks"); h != "" {
		o.netHooks = &netHooks{}
		if err := json.Unmarshal([]byte(h), o.netHooks); err != nil {
			return fmt.Errorf("--net-hooks: %w", err)
		}
	}
	if u, _ := opts.String("--units"); u != "" {
		o.units = &hostUnits{}
		if err := json.Unmarshal([]byte(u), o.units); err != nil {
			return fmt.Errorf("--units: %w", err)
		}
	}
	args, _ := opts["<arg>"].([]string)
	return runBwrap(o, args)
}

// On the host, bwrap and its helper log to the journal namespace of the host side once they know it: their stderr is
// that of nixpak's launcher, which supervise takes for the output of the sandbox and logs nowhere
var (
	hostOut    io.Writer = os.Stderr // For the commands they run
	endHostLog           = func() {}
)

func hostLog(u *hostUnits) {
	if u.SystemdCat == "" || u.Journal == "" {
		return
	}
	w, end, err := journal.Cat(u.SystemdCat, u.Journal, u.Prefix)
	if err != nil {
		slog.Warn("Logging to stderr", "err", err)
		return
	}
	prev := slog.Default()
	slog.SetDefault(slog.New(journal.Handler(w, true)))
	hostOut = w
	endHostLog = func() {
		slog.SetDefault(prev)
		hostOut = os.Stderr
		end()
		endHostLog = func() {}
	}
}

// The launcher said why already
type exitError int

func (e exitError) Error() string { return "exit status " + strconv.Itoa(int(e)) }

func progName(cfg *config) string {
	if cfg != nil && cfg.Sandbox != "" {
		return cfg.Sandbox
	}
	return "agent-sandbox"
}

// Shared by the launchers of every app. No sandbox reaches it: the module refuses a bind that holds it or lies in it,
// the ceiling of the permissions broker denies it and its host sockets refuse it
func runtimeDir() string {
	return filepath.Join(os.Getenv("XDG_RUNTIME_DIR"), "agent-sandbox")
}

func loadConfig(path string) (*config, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("Reading the config: %w", err)
	}
	var cfg config
	if err := json.Unmarshal(data, &cfg); err != nil {
		return nil, fmt.Errorf("Parsing the config: %w", err)
	}
	return &cfg, nil
}

func readVars(opts docopt.Opts) ([]string, error) {
	var data []byte
	if path, _ := opts.String("--vars-file"); path != "" {
		var err error
		if data, err = os.ReadFile(path); err != nil {
			return nil, fmt.Errorf("Reading the sandbox's environment: %w", err)
		}
		os.Remove(path)
	} else if s, _ := opts.String("--vars-fd"); s != "" {
		fd, err := strconv.Atoi(s)
		if err != nil {
			return nil, fmt.Errorf("--vars-fd: %w", err)
		}
		f := os.NewFile(uintptr(fd), "vars")
		defer f.Close()
		if data, err = io.ReadAll(f); err != nil {
			return nil, fmt.Errorf("Reading the sandbox's environment: %w", err)
		}
	}
	var vars []string
	for v := range strings.SplitSeq(string(data), "\x00") {
		if v != "" {
			vars = append(vars, v)
		}
	}
	return vars, nil
}
