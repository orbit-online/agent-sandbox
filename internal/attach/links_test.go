package attach

import (
	"errors"
	"os"
	"strconv"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/denied"
)

// L15, NoLinkSource: a link in the middle of a source fails the attach, naming it, the host's own as well as one the
// sandbox put where it writes; one at the last name is attached as the link, which M2 resolves in its own tree, where
// what it names isn't
func TestAttachSourceLinks(t *testing.T) {
	d := fixture(t, "w/", "secret/s", "docs/f", "w/last>$D/secret/s", "w/mid>$D/secret", "hostdocs>$D/docs")
	l := func(src string) *List {
		return &List{Mounts: []Mount{{Type: TypeBind, Source: d + "/" + src, Dest: "/m"}}}
	}
	for _, c := range []struct{ src, link string }{{"w/mid/s", "w/mid"}, {"hostdocs/f", "hostdocs"}} {
		err := into(t, held(t, t.TempDir()), l(c.src))
		if want := d + "/" + c.link + " is a link"; err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: %v, want %q", c.src, err, want)
		}
	}
	pid := held(t, t.TempDir())
	if err := into(t, pid, l("w/last")); err != nil {
		t.Fatal(err)
	}
	m := "/proc/" + strconv.Itoa(pid) + "/root/m"
	if target, err := os.Readlink(m); err != nil || target != d+"/secret/s" {
		t.Errorf("/m isn't the link: %q %v", target, err)
	}
	root, err := unix.Open("/proc/"+strconv.Itoa(pid)+"/root", unix.O_PATH|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(root)
	if fd, err := unix.Openat2(root, "m", &unix.OpenHow{Flags: unix.O_RDONLY | unix.O_CLOEXEC,
		Resolve: unix.RESOLVE_IN_ROOT}); err == nil {
		unix.Close(fd)
		t.Error("The link at /m resolves in M2 to what it names on the host")
	}
}

// The rule on the source as written, the state root through a host link as the host resolves it: a source in another
// launcher's state dir or the state root is refused, one in the sandbox's own state dir isn't
func TestAttachRefused(t *testing.T) {
	d := fixture(t, "state/other/o", "state/app/h", "statelink>$D/state")
	l := func(src string, root string) *List {
		return &List{Mounts: []Mount{{Type: TypeBind, Source: d + "/" + src, Dest: "/m"}},
			Rule: denied.Rule{StateRoot: d + "/" + root, StateDir: d + "/" + root + "/app", RuntimeDir: "agent-sandbox"}}
	}
	for _, c := range []struct{ src, root, want string }{
		{"state/other/o", "state", "another launcher's"},
		{"state/other/o", "statelink", "another launcher's"},
		{"state", "statelink", "holds the launchers' state dirs"},
		{"state/app/h", "state", ""},
		{"state/app/h", "statelink", ""},
	} {
		pid := held(t, t.TempDir())
		err := into(t, pid, l(c.src, c.root))
		if c.want == "" && err != nil || c.want != "" && (err == nil || !strings.Contains(err.Error(), c.want)) {
			t.Errorf("%s with the state root %s: %v, want %q", c.src, c.root, err, c.want)
		}
		if c.want == "" && read(pid, "/m") != "state/app/h" {
			t.Errorf("%s: nothing at /m", c.src)
		}
	}
}

// L15, NoLinkDest: a link in the middle of a destination, here one the sandbox put in its home, an attached mount,
// fails the attach; one at its last name gets the mount on top of it, at the path the list names, and a directory
// can't go there
func TestAttachDestLinks(t *testing.T) {
	d := fixture(t, "home/.claude>../../tmp", "home/token>../../tmp/token", "home/dir>../../tmp", "claude/c", "tok", "sub/")
	attach := func(m Mount) (int, error) {
		pid := held(t, t.TempDir())
		return pid, into(t, pid, &List{Mounts: []Mount{{Type: TypeBind, RW: true, Source: d + "/home", Dest: "/home/u"}, m}})
	}
	pid, err := attach(Mount{Type: TypeBind, Source: d + "/claude", Dest: "/home/u/.claude/x"})
	if err == nil || !strings.Contains(err.Error(), "/home/u/.claude is a link") {
		t.Errorf("A link in the middle of a destination: %v", err)
	}
	if _, err := os.Lstat("/proc/" + strconv.Itoa(pid) + "/root/tmp/x"); err == nil {
		t.Error("The attach followed the link")
	}
	pid, err = attach(Mount{Type: TypeBind, Source: d + "/tok", Dest: "/home/u/token"})
	if err != nil {
		t.Fatal(err)
	}
	if got := read(pid, "/home/u/token"); got != "tok" {
		t.Errorf("/home/u/token holds %q, want the mount on top of the link", got)
	}
	if _, err := os.Lstat("/proc/" + strconv.Itoa(pid) + "/root/tmp/token"); err == nil {
		t.Error("The attach followed the link")
	}
	if _, err := attach(Mount{Type: TypeBind, Source: d + "/sub", Dest: "/home/u/dir"}); err == nil {
		t.Error("A directory attached onto a link")
	}
}

// The /etc of the FHS env: a tmpfs with a link at passwd to /.host-etc/passwd, which nothing mounts. The bind goes on top
// of the dangling link, and the sandbox reads its source there
func TestAttachOntoEtcLink(t *testing.T) {
	d := fixture(t, "passwd")
	pid := held(t, t.TempDir())
	if err := os.Symlink("/.host-etc/passwd", "/proc/"+strconv.Itoa(pid)+"/root/etc/passwd"); err != nil {
		t.Fatal(err)
	}
	if err := into(t, pid, &List{Mounts: []Mount{{Type: TypeBind, Source: d + "/passwd", Dest: "/etc/passwd"}}}); err != nil {
		t.Fatal(err)
	}
	if got := read(pid, "/etc/passwd"); got != "passwd" {
		t.Errorf("/etc/passwd holds %q, want the bind on top of the link", got)
	}
}

// L15, VerifyAfterMount: a sandbox sharing a read-write bind's source renames a mount point the host made there between
// the walk and the move, and puts a directory of its own in its place
func TestAttachRename(t *testing.T) {
	d := fixture(t, "shared/", "sub/s")
	pid := held(t, t.TempDir())
	t.Setenv("ATTACH_TEST_RENAME", "/proj/sub")
	l := &List{Mounts: []Mount{
		{Type: TypeBind, RW: true, Source: d + "/shared", Dest: "/proj"},
		{Type: TypeBind, Source: d + "/sub", Dest: "/proj/sub"},
	}}
	if err := into(t, pid, l); err == nil || !strings.Contains(err.Error(), "isn't the mount attached there") {
		t.Errorf("A mount point renamed before the move: %v", err)
	}
}

// L16: a read-only bind is read-only all through, the mounts beneath its source too
func TestAttachReadOnlyTree(t *testing.T) {
	d := fixture(t, "ro/sub/")
	if err := unix.Mount("tmpfs", d+"/ro/sub", "tmpfs", 0, ""); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { unix.Unmount(d+"/ro/sub", unix.MNT_DETACH) })
	pid := held(t, t.TempDir())
	if err := into(t, pid, &List{Mounts: []Mount{{Type: TypeBind, Source: d + "/ro", Dest: "/r"}}}); err != nil {
		t.Fatal(err)
	}
	for _, p := range []string{"/r/x", "/r/sub/x"} {
		if err := os.WriteFile("/proc/"+strconv.Itoa(pid)+"/root"+p, nil, 0o644); !errors.Is(err, unix.EROFS) {
			t.Errorf("Write %s: %v", p, err)
		}
	}
	if opts := mountOpts(t, pid)["/r/sub"]; !strings.Contains(opts, ",ro,") {
		t.Errorf("/r/sub is mounted %s", opts)
	}
}

func TestParse(t *testing.T) {
	const rule = `"stateRoot":"/s","stateDir":"/s/a","runtimeDir":"x"`
	list := func(mounts string) string { return `{"mounts":[` + mounts + `],` + rule + `}` }
	for _, c := range []string{
		list(`{"type":"bind","source":"/a","dest":"/"}`),
		list(`{"type":"bind","source":"/a","dest":"/b/../c"}`),
		list(`{"type":"bind","source":"/a","dest":"/b"},{"type":"bind","rw":true,"source":"/c","dest":"/b"}`),
		list(`{"type":"tmpfs","source":"/a","dest":"/b"}`),
		list(`{"type":"bind","dest":"/b"}`),
		list(`{"type":"ro","source":"/a","dest":"/b"}`),
		list(`{"type":"dev","source":"/a","dest":"/b"}`),
		list(`{"kind":"ro","source":"/a","dest":"/b"}`),
		list(`{"type":"sysfs","source":"/sys","dest":"/sys"}`),
		list(`{"type":"sysfs","dest":"/sys","missing":"skip"}`),
		list(`{"type":"bind","source":"/a","dest":"/b","missing":"optional"}`),
		list(`{"type":"bind","source":"/a","dest":"/b","optional":true}`),
		list(`{"type":"tmpfs","dest":"/b","missing":"skip"}`),
		list(`{"type":"tmpfs","dest":"/b","missing":"create"}`),
		`{"mounts":[],"stateRoot":"s","stateDir":"s/a","runtimeDir":"x"}`,
		`{"mounts":[],"stateRoot":"/s","stateDir":"/t/a","runtimeDir":"x"}`,
		`{"mounts":[],"stateRoot":"/s","stateDir":"/s/a","runtimeDir":"a/b"}`,
		`{"mounts":[],"runtimeDir":"x"}`,
		`{"mounts":[],` + rule + `,"other":1}`,
	} {
		if _, err := parse(strings.NewReader(c)); err == nil {
			t.Errorf("Accepted %s", c)
		}
	}
	for _, c := range []string{
		list(`{"type":"tmpfs","dest":"/b"},{"type":"sysfs","rw":true,"dest":"/sys"}`),
		list(`{"type":"bind","source":"/a","dest":"/b","missing":"skip"},{"type":"bind","rw":true,"source":"/c","dest":"/c",` +
			`"missing":"create"},{"type":"bind","rw":true,"source":"/d","dest":"/d","missing":""}`),
	} {
		if _, err := parse(strings.NewReader(c)); err != nil {
			t.Errorf("%s: %v", c, err)
		}
	}
}

// Load fills the uid into a destination only: the list comes from the store, so nothing the sandbox writes reaches it
func TestLoadFillsUID(t *testing.T) {
	path := t.TempDir() + "/mounts.json"
	list := `{"mounts":[{"type":"bind","rw":true,"source":"/s/{uid}","dest":"/tmp/claude-{uid}"}],` +
		`"stateRoot":"/s","stateDir":"/s/a","runtimeDir":"x"}`
	if err := os.WriteFile(path, []byte(list), 0o644); err != nil {
		t.Fatal(err)
	}
	l, err := Load(path)
	if err != nil {
		t.Fatal(err)
	}
	want := Mount{Type: TypeBind, RW: true, Source: "/s/{uid}", Dest: "/tmp/claude-" + strconv.Itoa(os.Getuid())}
	if l.Mounts[0] != want {
		t.Errorf("Loaded %+v, want %+v", l.Mounts[0], want)
	}
}

// The broker's own mount joins the list under the same checks: a destination the list takes already is refused
func TestLoadExtra(t *testing.T) {
	path := t.TempDir() + "/mounts.json"
	list := `{"mounts":[{"type":"sysfs","dest":"/sys"}],"stateRoot":"/s","stateDir":"/s/a","runtimeDir":"x"}`
	if err := os.WriteFile(path, []byte(list), 0o644); err != nil {
		t.Fatal(err)
	}
	cg := Mount{Type: TypeBind, RW: true, Source: "/c", Dest: "/sys/fs/cgroup"}
	if l, err := Load(path, cg); err != nil || len(l.Mounts) != 2 || l.Mounts[1] != cg {
		t.Errorf("Loaded %+v, %v", l, err)
	}
	cg.Dest = "/sys"
	if _, err := Load(path, cg); err == nil {
		t.Error("Accepted a second mount at /sys")
	}
}
