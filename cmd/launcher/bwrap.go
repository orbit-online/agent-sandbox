package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/attach"
)

// From 20 up, clear of the fds nixpak's launcher passes (3 and 4) and the FHS env's (22 and 23)
const (
	bwrapInfoFd  = 20
	bwrapBlockFd = 21
	bwrapHoldFd  = 24
)

type bwrapOpts struct {
	mode, bwrap, newuidmap, newgidmap, subidBroker, mounts, permissionsBroker, hold string
	net                                                                             *netSetup
	hooks                                                                           *sandboxHooks
	units                                                                           *hostUnits
}

type helperSpec struct {
	NewUIDMap string        `json:"newuidmap"`
	NewGIDMap string        `json:"newgidmap"`
	UIDMap    []int         `json:"uidMap"`
	GIDMap    []int         `json:"gidMap"`
	CgRoot    string        `json:"cgRoot,omitempty"` // The cgroup of the app's unit
	Ctl       []string      `json:"ctl,omitempty"`    // The controllers for sandbox/
	Forward   bool          `json:"forward"`          // Pass the info on to nixpak's launcher
	Hold      string        `json:"hold,omitempty"`   // sandbox-hold
	Net       *netSetup     `json:"net,omitempty"`
	Hooks     *sandboxHooks `json:"hooks,omitempty"`
	Units     *hostUnits    `json:"units,omitempty"`
}

// bwrap mounts the root it builds on /tmp of the mount namespace it starts in, and the bwrap of the FHS env starts in
// M1, where nothing else makes a /tmp: the mount list puts the /tmp of the sandbox in M2
var m1Tmp = []string{"--dir", "/tmp"}

// Unprivileged, bwrap writes one-id maps alone: the helper maps the range with newuidmap and newgidmap
func runBwrap(o bwrapOpts, args []string) error {
	uid, gid := os.Getuid(), os.Getgid()
	u, err := user.Current()
	if err != nil {
		return err
	}
	spec := helperSpec{NewUIDMap: o.newuidmap, NewGIDMap: o.newgidmap}
	var forward *os.File
	var pass []string
	switch o.mode {
	case "subid":
		// nixpak's launcher puts --info-fd first for the app; its D-Bus proxy runs in a plain bwrap
		if len(args) == 0 || args[0] != "--info-fd" {
			return syscall.Exec(o.bwrap, append([]string{o.bwrap}, args...), os.Environ())
		}
		if spec.UIDMap, err = readSubid("/etc/subuid", u.Username, uid); err == nil {
			spec.GIDMap, err = readSubid("/etc/subgid", u.Username, gid)
		}
		if err != nil {
			return fmt.Errorf("%w in /etc/subuid and /etc/subgid", err)
		}
		// --unshare-user-try gives way to the --unshare-user every bwrap here gets
		rest := []string{}
		for i := 0; i < len(args); i++ {
			if args[i] == "--" {
				rest = args[i:]
				break
			}
			switch args[i] {
			case "--unshare-user-try":
			case "--info-fd":
				fd, err := strconv.Atoi(args[i+1])
				if err != nil {
					return fmt.Errorf("--info-fd %q", args[i+1])
				}
				// The caller reads it to EOF, which bwrap or the broker holding it would keep from coming
				unix.CloseOnExec(fd)
				forward = os.NewFile(uintptr(fd), "info")
				spec.Forward = true
				i++
			default:
				pass = append(pass, args[i])
			}
		}
		if o.units == nil || o.mounts == "" {
			return errors.New("Mode subid needs --units and --mounts")
		}
		hostLog(o.units)
		mounts, err := attach.Load(o.mounts)
		if err != nil {
			return err
		}
		identity, err := identityArgs(mounts, o.units)
		if err != nil {
			return err
		}
		cgRO, err := layOutCgroups(&spec)
		if err != nil {
			return err
		}
		sock, err := startSubidBroker(o.units, o.subidBroker, o.mounts, spec.CgRoot+"/sandbox", cgRO)
		if err != nil {
			return err
		}
		pass = append(append(pass, m1Tmp...), "--bind", sock, "/run/subid-broker.sock")
		pass = append(append(pass, identity...), rest...)
		spec.Net = o.net
		spec.Hooks = o.hooks
		spec.Units = o.units
	case "parent":
		if err := parentMaps(&spec, u.Username, uid, gid); err != nil {
			return err
		}
		pass = args
		spec.Hold = o.hold
		// Before this bwrap copies the mount namespace, so folder grants mounted later reach the app
		if fi, err := os.Stat("/run/permissions"); err == nil && fi.IsDir() {
			if err := exec.Command(o.permissionsBroker, "share").Run(); err != nil {
				fmt.Fprintln(os.Stderr, "agent-sandbox: No folder grants: the permissions broker didn't share /run/permissions")
			}
		}
	default:
		return fmt.Errorf("Unknown mode %s", o.mode)
	}
	return execBwrap(o.bwrap, spec, forward, pass)
}

func execBwrap(bwrap string, spec helperSpec, forward *os.File, args []string) error {
	infoR, infoW, err := os.Pipe()
	if err != nil {
		return err
	}
	blockR, blockW, err := os.Pipe()
	if err != nil {
		return err
	}
	self, err := os.Executable()
	if err != nil {
		return err
	}
	js, err := json.Marshal(spec)
	if err != nil {
		return err
	}
	var holdR, holdW *os.File
	if spec.Hold != "" {
		if holdR, holdW, err = os.Pipe(); err != nil {
			return err
		}
	}
	helper := exec.Command(self, "bwrap-helper", string(js))
	helper.Stdout, helper.Stderr = os.Stdout, os.Stderr
	helper.ExtraFiles = []*os.File{infoR, blockW, forward, holdW}
	if err := helper.Start(); err != nil {
		return fmt.Errorf("Start the helper: %w", err)
	}
	infoR.Close()
	blockW.Close()
	if forward != nil {
		forward.Close()
	}
	// Only the helper holds it: bwrap takes EOF as a go too
	if holdW != nil {
		holdW.Close()
	}
	// bwrap roots the cgroup namespace of its child where bwrap is when it clones it
	if spec.CgRoot != "" {
		if err := os.WriteFile(spec.CgRoot+"/sandbox/cgroup.procs", []byte(strconv.Itoa(os.Getpid())), 0); err != nil {
			return err
		}
	}
	if err := unix.Dup2(int(infoW.Fd()), bwrapInfoFd); err != nil {
		return err
	}
	if err := unix.Dup2(int(blockR.Fd()), bwrapBlockFd); err != nil {
		return err
	}
	// systemd-cat would hold whatever fds this process passes bwrap
	endHostLog()
	argv := []string{bwrap, "--unshare-user", "--info-fd", strconv.Itoa(bwrapInfoFd), "--userns-block-fd",
		strconv.Itoa(bwrapBlockFd)}
	if holdR != nil {
		if err := unix.Dup2(int(holdR.Fd()), bwrapHoldFd); err != nil {
			return err
		}
		argv = append(argv, "--block-fd", strconv.Itoa(bwrapHoldFd))
	}
	argv = append(argv, args...)
	return syscall.Exec(bwrap, argv, os.Environ())
}

func readSubid(path, user string, own int) ([]int, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return subidMap(f, user, own)
}

// subid-broker gets the pid of this process, which becomes bwrap, and ends with it
func startSubidBroker(u *hostUnits, broker, mounts, cgroup string, cgroupRO bool) (string, error) {
	sock := filepath.Join(runtimeDir(), fmt.Sprintf("subid-broker-%d.sock", os.Getpid()))
	if err := os.MkdirAll(filepath.Dir(sock), 0o700); err != nil {
		return "", err
	}
	args := []string{broker}
	if cgroupRO {
		args = append(args, "--cgroup-ro")
	}
	args = append(args, sock, strconv.Itoa(os.Getpid()), mounts, cgroup)
	if err := u.start("subid", u.Journal, "subid-broker", nil, args...); err != nil {
		return "", err
	}
	for range 50 {
		if fi, err := os.Stat(sock); err == nil && fi.Mode()&os.ModeSocket != 0 {
			return sock, nil
		}
		time.Sleep(100 * time.Millisecond)
	}
	// Its pidfd may name another process by now, once this one is gone (models/launch-host.als, L8window)
	u.stop("subid")
	return "", errors.New("subid-broker didn't start")
}

// The FHS env builds /etc from its rootfs and a fixed list of host entries, so the subuid and subgid lines go in as
// data on fds 22 and 23, which extraBwrapArgs of the module bind after its /etc tmpfs
func parentMaps(spec *helperSpec, user string, uid, gid int) error {
	for _, m := range []struct {
		path string
		into *[]int
		own  int
		fd   int
	}{{"/proc/self/uid_map", &spec.UIDMap, uid, 22}, {"/proc/self/gid_map", &spec.GIDMap, gid, 23}} {
		f, err := os.Open(m.path)
		if err != nil {
			return err
		}
		*m.into, err = identityMap(f)
		f.Close()
		if err != nil {
			return err
		}
		if err := dataFd(subidLines(*m.into, user, m.own), m.fd); err != nil {
			return err
		}
	}
	return nil
}

// data fits the pipe buffer: nothing reads it before bwrap runs
func dataFd(data string, fd int) error {
	r, w, err := os.Pipe()
	if err != nil {
		return err
	}
	if _, err := w.WriteString(data); err != nil {
		return err
	}
	w.Close()
	defer r.Close()
	return unix.Dup2(int(r.Fd()), fd)
}

// The unit starts in supervisor/ (DelegateSubgroup=), where this process and nixpak's launcher stay. sandbox/, the
// root of the cgroup namespace of the sandbox, holds no process, so its children can have controllers; the helper
// moves bwrap's child into sandbox/app/.
// nsdelegate guards only the root of the cgroup namespace of the writer: from a nested one, rooted at app/, the
// sandbox writes the files of sandbox/. So the caps go on the cgroup of the unit, which it has no path to
func layOutCgroups(spec *helperSpec) (bool, error) {
	// cgroup v2 alone: one line, 0::PATH
	self, err := os.ReadFile("/proc/self/cgroup")
	if err != nil {
		return false, err
	}
	cg := strings.TrimPrefix(strings.TrimSpace(string(self)), "0::")
	parent, ok := strings.CutSuffix(cg, "/supervisor")
	if !ok {
		return false, fmt.Errorf("Not in the app's unit's supervisor cgroup but in %s", cg)
	}
	spec.CgRoot = "/sys/fs/cgroup" + parent
	// Unbounded, the cgroups of the sandbox would cost the kernel memory without end. 64 below sandbox/, app/ included,
	// 4 deep: 66 and 5 counted from the cgroup of the unit
	for f, v := range map[string]string{"cgroup.max.descendants": "66", "cgroup.max.depth": "5"} {
		if err := os.WriteFile(filepath.Join(spec.CgRoot, f), []byte(v), 0); err != nil {
			return false, err
		}
	}
	if err := os.Mkdir(spec.CgRoot+"/sandbox", 0o755); err != nil {
		return false, err
	}
	if err := os.Mkdir(spec.CgRoot+"/sandbox/app", 0o755); err != nil {
		return false, err
	}
	ro, err := cgroupReadOnly()
	if err != nil {
		return false, err
	}
	// cpu for the weights of its scopes; cpuset, where the host delegates it (delegateCpuset), for k3s and kubelet
	have, err := os.ReadFile(spec.CgRoot + "/cgroup.controllers")
	if err != nil {
		return false, err
	}
	for _, c := range []string{"memory", "pids", "cpu", "cpuset"} {
		for _, h := range strings.Fields(string(have)) {
			if h == c {
				spec.Ctl = append(spec.Ctl, "+"+c)
			}
		}
	}
	if len(spec.Ctl) > 0 {
		if err := os.WriteFile(spec.CgRoot+"/cgroup.subtree_control", []byte(strings.Join(spec.Ctl, " ")), 0); err != nil {
			return false, err
		}
	}
	return ro, nil
}

// Without nsdelegate the kernel neither keeps the sandbox from the files of its root nor checks moves against its
// namespace, so the bind is read-only and the sandbox runs without its systemd --user. A cgroup2 mount of its own in
// nested user and cgroup namespaces (FS_USERNS_MOUNT) still writes its subtree, and nothing outside sandbox/. Nor can
// it set nsdelegate: only a mount in the host cgroup namespace sets the options of the superblock
// (apply_cgroup_root_flags in kernel/cgroup/cgroup.c)
func cgroupReadOnly() (bool, error) {
	mi, err := os.ReadFile("/proc/self/mountinfo")
	if err != nil {
		return false, err
	}
	// The options of the superblock, last on the line: the same for every cgroup2 mount
	flags := ""
	for line := range strings.SplitSeq(string(mi), "\n") {
		if strings.Contains(line, " - cgroup2 ") {
			f := strings.Fields(line)
			flags = f[len(f)-1]
			break
		}
	}
	if strings.Contains(","+flags+",", ",nsdelegate,") {
		return false, nil
	}
	if flags == "" {
		flags = "none"
	}
	slog.Warn("cgroup2 is mounted without nsdelegate, so the sandbox's cgroup is bound read-only and it runs without its "+
		"systemd --user. The sandbox can still write its own cgroups through a cgroup2 mount of its own, though nothing "+
		"outside them. A cgroup2 mount in the host's cgroup namespace without the option clears it (cilium's at "+
		"/run/cilium/cgroupv2 does). As root, 'mount -o remount,nsdelegate,memory_recursiveprot,memory_hugetlb_accounting "+
		"/sys/fs/cgroup' restores systemd's options; then start the app again", "options", flags)
	return true, nil
}
