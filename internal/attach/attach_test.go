package attach

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/denied"
)

// The tests run as the host in a user and mount namespace of their own, so a source can have mounts beneath it. The
// test binary is also the helper (attach), and the sandbox: u1 in U1 with uts and network namespaces of its own, and
// the held child m2 in U2 below it
func TestMain(m *testing.M) {
	if len(os.Args) == 2 && os.Args[1] == "attach" {
		if d := os.Getenv("ATTACH_TEST_RENAME"); d != "" {
			beforeMove = func(dest string) {
				if dest == d && (os.Rename(dest, dest+".old") != nil || os.Mkdir(dest, 0o755) != nil) {
					os.Exit(3)
				}
			}
		}
		if err := Helper(os.Stdin); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		os.Exit(0)
	}
	switch os.Getenv("ATTACH_TEST") {
	case "u1":
		m2 := exec.Command("/proc/self/exe")
		m2.Env = append(os.Environ(), "ATTACH_TEST=m2")
		m2.Stdin, m2.Stdout, m2.Stderr = os.Stdin, os.Stdout, os.Stderr
		m2.SysProcAttr = ownUserns(syscall.CLONE_NEWNS)
		must(m2.Start(), "Start M2")
		os.Stdout.WriteString(strconv.Itoa(m2.Process.Pid) + "\n")
		m2.Wait()
		os.Exit(0)
	case "m2":
		heldChild()
		os.Exit(0)
	case "":
		cmd := exec.Command("/proc/self/exe", os.Args[1:]...)
		cmd.Env = append(os.Environ(), "ATTACH_TEST=host")
		cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
		cmd.SysProcAttr = ownUserns(syscall.CLONE_NEWNS)
		if err := cmd.Run(); err != nil {
			var exit *exec.ExitError
			if errors.As(err, &exit) {
				os.Exit(exit.ExitCode())
			}
			fmt.Fprintln(os.Stderr, "Start the tests in a user namespace of their own:", err)
			os.Exit(1)
		}
		os.Exit(0)
	}
	os.Exit(m.Run())
}

func ownUserns(flags uintptr) *syscall.SysProcAttr {
	return &syscall.SysProcAttr{
		Cloneflags:  syscall.CLONE_NEWUSER | flags,
		UidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: os.Getuid(), Size: 1}},
		GidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: os.Getgid(), Size: 1}},
	}
}

func must(err error, what string) {
	if err != nil {
		fmt.Fprintf(os.Stderr, "%s: %v\n", what, err)
		os.Exit(1)
	}
}

// heldChild is M2 as bwrap leaves it at the hold: a tmpfs root after pivot_root, with a tmpfs at /etc and /tmp and a
// read-only bind at /ro
func heldChild() {
	base := os.Getenv("ATTACH_BASE")
	must(unix.Mount("", "/", "", unix.MS_PRIVATE|unix.MS_REC, ""), "Make / private")
	must(unix.Mount("tmpfs", base, "tmpfs", 0, ""), "Mount the root")
	for _, d := range []string{"etc", "tmp", "ro", "old"} {
		must(os.Mkdir(filepath.Join(base, d), 0o755), "Make "+d)
	}
	must(unix.Mount("tmpfs", base+"/etc", "tmpfs", 0, ""), "Mount /etc")
	must(unix.Mount("tmpfs", base+"/tmp", "tmpfs", 0, ""), "Mount /tmp")
	must(unix.Mount(os.Getenv("ATTACH_RO"), base+"/ro", "", unix.MS_BIND|unix.MS_REC, ""), "Bind /ro")
	must(unix.MountSetattr(unix.AT_FDCWD, base+"/ro", 0, &unix.MountAttr{Attr_set: unix.MOUNT_ATTR_RDONLY}), "Remount /ro")
	must(unix.PivotRoot(base, base+"/old"), "pivot_root")
	must(unix.Chdir("/"), "chdir")
	must(unix.Unmount("/old", unix.MNT_DETACH), "Unmount the old root")
	must(os.Remove("/old"), "Remove /old")
	os.Stdout.WriteString("ready\n")
	io.Copy(io.Discard, os.Stdin)
}

// held starts the sandbox, M2 held with roDir at /ro, and returns M2's pid
func held(t *testing.T, roDir string) int {
	t.Helper()
	cmd := exec.Command("/proc/self/exe")
	cmd.Env = append(os.Environ(), "ATTACH_TEST=u1", "ATTACH_BASE="+t.TempDir(), "ATTACH_RO="+roDir)
	cmd.Stderr = os.Stderr
	cmd.SysProcAttr = ownUserns(syscall.CLONE_NEWUTS | syscall.CLONE_NEWNET)
	in, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { in.Close(); cmd.Wait() })
	// u1 writes the pid and M2 "ready" to the same pipe, in either order
	r := bufio.NewReader(out)
	pid, ready := 0, false
	for range 2 {
		line, err := r.ReadString('\n')
		if line == "ready\n" {
			ready = true
			continue
		}
		n, perr := strconv.Atoi(strings.TrimSpace(line))
		if perr != nil {
			t.Fatalf("Neither M2's pid nor ready: %q %v", line, err)
		}
		pid = n
	}
	if !ready || pid == 0 {
		t.Fatalf("M2's pid %d, ready %v", pid, ready)
	}
	return pid
}

// into attaches l into pid's mount namespace as subid-broker does
func into(t *testing.T, pid int, l *List) error {
	t.Helper()
	open := func(kind string) *os.File {
		f, err := os.Open("/proc/" + strconv.Itoa(pid) + "/ns/" + kind)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { f.Close() })
		return f
	}
	mnt, uts, net := open("mnt"), open("uts"), open("net")
	owner, err := unix.IoctlRetInt(int(mnt.Fd()), unix.NS_GET_USERNS)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(owner)
	u1, err := unix.IoctlRetInt(owner, unix.NS_GET_PARENT)
	if err != nil {
		t.Fatal(err)
	}
	u1F := os.NewFile(uintptr(u1), "u1")
	defer u1F.Close()
	if l.Rule == (denied.Rule{}) {
		l.Rule = testRule
	}
	return l.Into(u1F, mnt, uts, net)
}

// A rule whose state dirs hold no fixture
var testRule = denied.Rule{StateRoot: "/nonexistent/state", StateDir: "/nonexistent/state/app",
	RuntimeDir: "agent-sandbox"}

// mountOpts are the options of the mount on top at each mount point of pid
func mountOpts(t *testing.T, pid int) map[string]string {
	t.Helper()
	data, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/mountinfo")
	if err != nil {
		t.Fatal(err)
	}
	opts := map[string]string{}
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		f := strings.Fields(line)
		opts[f[4]] = "," + f[5] + ","
	}
	return opts
}

// fixture makes the named files (a trailing / for a directory, "a>b" for a link) below a new directory
func fixture(t *testing.T, entries ...string) string {
	t.Helper()
	dir := t.TempDir()
	for _, e := range entries {
		p := filepath.Join(dir, strings.TrimSuffix(e, "/"))
		var err error
		if name, target, ok := strings.Cut(e, ">"); ok {
			p = filepath.Join(dir, name)
			if err = os.MkdirAll(filepath.Dir(p), 0o755); err == nil {
				err = os.Symlink(strings.ReplaceAll(target, "$D", dir), p)
			}
		} else if strings.HasSuffix(e, "/") {
			err = os.MkdirAll(p, 0o755)
		} else if err = os.MkdirAll(filepath.Dir(p), 0o755); err == nil {
			err = os.WriteFile(p, []byte(e), 0o644)
		}
		if err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func read(pid int, path string) string {
	data, _ := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/root" + path)
	return string(data)
}

// L12, DepthOrder: given deepest first, every mount lands as listed, none hidden: rw below ro, binds below the tmpfs
// at /etc and /tmp, a tmpfs, a device; ro by kind, nosuid on all, nodev on all but the device node; the root read-only
// after (RemountLast)
func TestAttachOrder(t *testing.T) {
	d := fixture(t, "data/rw/", "data/f", "rw/w", "token", "scratch/s")
	pid := held(t, t.TempDir())
	l := &List{Mounts: []Mount{
		{Type: TypeBind, RW: true, Source: d + "/rw", Dest: "/data/rw"},
		{Type: TypeBind, Source: d + "/token", Dest: "/etc/secrets.d/token"},
		{Type: TypeBind, RW: true, Source: d + "/scratch", Dest: "/tmp/claude-0"},
		{Type: TypeBind, Source: d + "/data", Dest: "/data"},
		{Type: TypeTmpfs, RW: true, Dest: "/var"},
		{Type: TypeBind, RW: true, Source: "/dev/null", Dest: "/null"},
	}}
	if err := into(t, pid, l); err != nil {
		t.Fatal(err)
	}
	for path, want := range map[string]string{"/data/f": d + "/data/f", "/data/rw/w": d + "/rw/w",
		"/etc/secrets.d/token": d + "/token", "/tmp/claude-0/s": d + "/scratch/s"} {
		if got := read(pid, path); got != strings.TrimPrefix(want, d+"/") {
			t.Errorf("%s holds %q, want %s's", path, got, want)
		}
	}
	opts := mountOpts(t, pid)
	for point, want := range map[string][]string{"/": {",ro,"}, "/data": {",ro,", ",nodev,"},
		"/data/rw": {",rw,", ",nodev,"}, "/etc/secrets.d/token": {",ro,", ",nodev,"}, "/tmp/claude-0": {",rw,", ",nodev,"},
		"/var": {",rw,", ",nodev,"}, "/null": {",rw,"}} {
		for _, w := range append(want, ",nosuid,") {
			if point == "/" && w == ",nosuid," {
				continue
			}
			if !strings.Contains(opts[point], w) {
				t.Errorf("%s is mounted with %s, want %s", point, opts[point], w)
			}
		}
	}
	if strings.Contains(opts["/null"], ",nodev,") {
		t.Errorf("The device is mounted nodev: %s", opts["/null"])
	}
}

// L12, RemountLast: a failed attach leaves the root writable, so the init of the FHS env refuses to run the app. And a
// mount point inside a read-only source isn't made: the host's directory stays as it was
func TestAttachFailedKeepsRootWritable(t *testing.T) {
	d := fixture(t, "data/f", "rw/")
	pid := held(t, t.TempDir())
	l := &List{Mounts: []Mount{
		{Type: TypeBind, Source: d + "/data", Dest: "/data"},
		{Type: TypeBind, RW: true, Source: d + "/rw", Dest: "/data/missing"},
	}}
	if err := into(t, pid, l); err == nil || !strings.Contains(err.Error(), "read-only") {
		t.Errorf("A mount point in a read-only source: %v", err)
	}
	if opts := mountOpts(t, pid)["/"]; !strings.Contains(opts, ",rw,") {
		t.Errorf("/ is mounted %s after a failed attach", opts)
	}
	if _, err := os.Stat(d + "/data/missing"); err == nil {
		t.Error("The attach made a directory in a read-only source")
	}
}

// A read-only tmpfs with a bind below it, as a /sys made of parts: the tmpfs is read-only once the bind's mount point
// is made in it
func TestAttachReadOnlyTmpfs(t *testing.T) {
	d := fixture(t, "cpu/online")
	pid := held(t, t.TempDir())
	l := &List{Mounts: []Mount{
		{Type: TypeBind, Source: d + "/cpu", Dest: "/sys/devices/system/cpu"},
		{Type: TypeTmpfs, Dest: "/sys"},
	}}
	if err := into(t, pid, l); err != nil {
		t.Fatal(err)
	}
	if got := read(pid, "/sys/devices/system/cpu/online"); got != "cpu/online" {
		t.Errorf("The bind below the tmpfs holds %q", got)
	}
	opts := mountOpts(t, pid)
	for _, point := range []string{"/sys", "/sys/devices/system/cpu"} {
		if !strings.Contains(opts[point], ",ro,") {
			t.Errorf("%s is mounted %s, want ro", point, opts[point])
		}
	}
}
