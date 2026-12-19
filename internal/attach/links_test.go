package attach

import (
	"errors"
	"os"
	"strconv"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

// L15, NoLinkSource: a link in the middle of a source fails the attach, naming it, the host's own as well as one the
// sandbox put where it writes; one at the last name is attached as the link, which M2 resolves in its own tree, where
// what it names isn't
func TestAttachSourceLinks(t *testing.T) {
	d := fixture(t, "w/", "secret/s", "docs/f", "w/last>$D/secret/s", "w/mid>$D/secret", "hostdocs>$D/docs")
	l := func(src string) *List { return &List{Mounts: []Mount{{Kind: "ro", Source: d + "/" + src, Dest: "/m"}}} }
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

// sourceRefusal on the source as written, a state dir listed through a host link as the host resolves it: a source in
// another launcher's state dir is refused, the sandbox's own home in it isn't
func TestAttachRefused(t *testing.T) {
	d := fixture(t, "state/other/o", "state/home/h", "statelink>$D/state")
	l := func(src string, stateDir string) *List {
		return &List{Mounts: []Mount{{Kind: "ro", Source: d + "/" + src, Dest: "/m"}},
			StateDirs: []string{d + "/" + stateDir}, Own: []string{d + "/state/home"}}
	}
	for _, c := range []struct{ src, stateDir, want string }{
		{"state/other/o", "state", "a launcher's state dir"},
		{"state/other/o", "statelink", "a launcher's state dir"},
		{"state/home/h", "state", ""},
	} {
		pid := held(t, t.TempDir())
		err := into(t, pid, l(c.src, c.stateDir))
		if c.want == "" && err != nil || c.want != "" && (err == nil || !strings.Contains(err.Error(), c.want)) {
			t.Errorf("%s with the state dir %s: %v, want %q", c.src, c.stateDir, err, c.want)
		}
		if c.want == "" && read(pid, "/m") != "state/home/h" {
			t.Errorf("%s: nothing at /m", c.src)
		}
	}
}

// An optional bind is skipped when nothing is at its source, never when a link lies in the middle of its path or
// sourceRefusal denies it, and a bind that isn't optional fails on a missing source
func TestAttachOptional(t *testing.T) {
	d := fixture(t, "w/", "w/gone>$D/missing", "state/s", "here/h")
	l := func(m ...Mount) *List { return &List{Mounts: m, StateDirs: []string{d + "/state"}} }
	pid := held(t, t.TempDir())
	if err := into(t, pid, l(Mount{Kind: "ro", Source: d + "/missing", Dest: "/m", Optional: true},
		Mount{Kind: "ro", Source: d + "/here", Dest: "/here", Optional: true})); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat("/proc/" + strconv.Itoa(pid) + "/root/m"); err == nil {
		t.Error("A skipped bind has a mount point")
	}
	if read(pid, "/here/h") != "here/h" {
		t.Error("An optional bind whose source exists isn't attached")
	}
	for _, c := range []struct {
		m    Mount
		want string
	}{
		{Mount{Kind: "ro", Source: d + "/w/gone/x", Dest: "/m", Optional: true}, "w/gone is a link"},
		{Mount{Kind: "ro", Source: d + "/state", Dest: "/m", Optional: true}, "a launcher's state dir"},
		{Mount{Kind: "ro", Source: d + "/missing", Dest: "/m"}, unix.ENOENT.Error()},
	} {
		if err := into(t, held(t, t.TempDir()), l(c.m)); err == nil || !strings.Contains(err.Error(), c.want) {
			t.Errorf("%+v: %v, want %q", c.m, err, c.want)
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
		return pid, into(t, pid, &List{Mounts: []Mount{{Kind: "rw", Source: d + "/home", Dest: "/home/u"}, m}})
	}
	pid, err := attach(Mount{Kind: "ro", Source: d + "/claude", Dest: "/home/u/.claude/x"})
	if err == nil || !strings.Contains(err.Error(), "/home/u/.claude is a link") {
		t.Errorf("A link in the middle of a destination: %v", err)
	}
	if _, err := os.Lstat("/proc/" + strconv.Itoa(pid) + "/root/tmp/x"); err == nil {
		t.Error("The attach followed the link")
	}
	pid, err = attach(Mount{Kind: "ro", Source: d + "/tok", Dest: "/home/u/token"})
	if err != nil {
		t.Fatal(err)
	}
	if got := read(pid, "/home/u/token"); got != "tok" {
		t.Errorf("/home/u/token holds %q, want the mount on top of the link", got)
	}
	if _, err := os.Lstat("/proc/" + strconv.Itoa(pid) + "/root/tmp/token"); err == nil {
		t.Error("The attach followed the link")
	}
	if _, err := attach(Mount{Kind: "ro", Source: d + "/sub", Dest: "/home/u/dir"}); err == nil {
		t.Error("A directory attached onto a link")
	}
}

// L15, VerifyAfterMount: a sandbox sharing a read-write bind's source renames a mount point the host made there between
// the walk and the move, and puts a directory of its own in its place
func TestAttachRename(t *testing.T) {
	d := fixture(t, "shared/", "sub/s")
	pid := held(t, t.TempDir())
	t.Setenv("ATTACH_TEST_RENAME", "/proj/sub")
	l := &List{Mounts: []Mount{
		{Kind: "rw", Source: d + "/shared", Dest: "/proj"},
		{Kind: "ro", Source: d + "/sub", Dest: "/proj/sub"},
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
	if err := into(t, pid, &List{Mounts: []Mount{{Kind: "ro", Source: d + "/ro", Dest: "/r"}}}); err != nil {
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
	for _, c := range []string{
		`{"mounts":[{"kind":"ro","source":"/a","dest":"/"}],"runtimeDir":"x"}`,
		`{"mounts":[{"kind":"ro","source":"/a","dest":"/b/../c"}],"runtimeDir":"x"}`,
		`{"mounts":[{"kind":"ro","source":"/a","dest":"/b"},{"kind":"rw","source":"/c","dest":"/b"}],"runtimeDir":"x"}`,
		`{"mounts":[{"kind":"tmpfs","source":"/a","dest":"/b"}],"runtimeDir":"x"}`,
		`{"mounts":[{"kind":"ro","dest":"/b"}],"runtimeDir":"x"}`,
		`{"mounts":[{"kind":"bind","source":"/a","dest":"/b"}],"runtimeDir":"x"}`,
		`{"mounts":[],"stateDirs":["w"],"runtimeDir":"x"}`,
		`{"mounts":[{"kind":"dev","source":"/a","dest":"/b"}],"runtimeDir":"x"}`,
		`{"mounts":[],"runtimeDir":"a/b"}`,
		`{"mounts":[],"runtimeDir":"x","other":1}`,
		`{"mounts":[{"kind":"tmpfs","dest":"/b","optional":true}],"runtimeDir":"x"}`,
	} {
		if _, err := parse(strings.NewReader(c)); err == nil {
			t.Errorf("Accepted %s", c)
		}
	}
	if _, err := parse(strings.NewReader(`{"mounts":[{"kind":"tmpfs","dest":"/b"}],"runtimeDir":"x"}`)); err != nil {
		t.Error(err)
	}
}

// Load fills the uid into a destination only: the list comes from the store, so nothing the sandbox writes reaches it
func TestLoadFillsUID(t *testing.T) {
	path := t.TempDir() + "/mounts.json"
	list := `{"mounts":[{"kind":"rw","source":"/s/{uid}","dest":"/tmp/claude-{uid}"}],"runtimeDir":"x"}`
	if err := os.WriteFile(path, []byte(list), 0o644); err != nil {
		t.Fatal(err)
	}
	l, err := Load(path)
	if err != nil {
		t.Fatal(err)
	}
	want := Mount{Kind: "rw", Source: "/s/{uid}", Dest: "/tmp/claude-" + strconv.Itoa(os.Getuid())}
	if l.Mounts[0] != want {
		t.Errorf("Loaded %+v, want %+v", l.Mounts[0], want)
	}
}
