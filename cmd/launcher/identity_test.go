package main

import (
	"os"
	"os/user"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/orbit-online/agent-sandbox/internal/attach"
)

// root, the user with the uid and primary group of the host under the name and home of the sandbox, nobody; each group
// of the user once, the primary one without members, those of root and nobody not twice, the one named after the user
// renamed
func TestAccounts(t *testing.T) {
	u := &user.User{Username: "u", Uid: "1000", Gid: "100", HomeDir: "/home/u", Name: "Real Name"}
	groups := []*user.Group{{Gid: "100", Name: "users"}, {Gid: "1", Name: "wheel"}, {Gid: "1", Name: "wheel"},
		{Gid: "1000", Name: "u"}, {Gid: "0", Name: "root"}, {Gid: "65534", Name: "nogroup"}}
	for _, c := range []struct{ name, home, passwd, group string }{
		{"u", "/home/u", "u:x:1000:100::/home/u:/bin/sh\n", "users:x:100:\nwheel:x:1:u\nu:x:1000:u\n"},
		{"user", "/home/user", "user:x:1000:100::/home/user:/bin/sh\n", "users:x:100:\nwheel:x:1:user\nuser:x:1000:user\n"},
	} {
		passwd, group := accounts(u, groups, account{Name: c.name, Home: c.home}, "/bin/sh")
		wantPasswd := "root:x:0:0::/root:/bin/sh\n" + c.passwd +
			"nobody:x:65534:65534::/var/empty:/run/current-system/sw/bin/nologin\n"
		if passwd != wantPasswd {
			t.Errorf("passwd:\n%s\nwant:\n%s", passwd, wantPasswd)
		}
		if want := "root:x:0:\n" + c.group + "nogroup:x:65534:\n"; group != want {
			t.Errorf("group:\n%s\nwant:\n%s", group, want)
		}
	}
}

func all(dir string) map[string]string {
	return map[string]string{"machine-id": dir + "/machine-id", "passwd": dir + "/passwd", "group": dir + "/group"}
}

// The machine id is a version 4 UUID, made once and kept; passwd and group are rewritten, as files of mode 644
func TestWriteIdentity(t *testing.T) {
	d := t.TempDir() + "/etc"
	if err := writeIdentity(all(d), "/bin/sh", account{Name: "user", Home: "/home/user"}); err != nil {
		t.Fatal(err)
	}
	id, err := os.ReadFile(d + "/machine-id")
	if err != nil || !regexp.MustCompile(`^[0-9a-f]{12}4[0-9a-f]{3}[89ab][0-9a-f]{15}\n$`).Match(id) {
		t.Fatalf("machine-id %q %v", id, err)
	}
	os.WriteFile(d+"/passwd", []byte("stale"), 0o600)
	if err := writeIdentity(all(d), "/bin/sh", account{Name: "user", Home: "/home/user"}); err != nil {
		t.Fatal(err)
	}
	if again, _ := os.ReadFile(d + "/machine-id"); string(again) != string(id) {
		t.Errorf("The machine id changed: %q, was %q", again, id)
	}
	for _, f := range []string{"passwd", "group", "machine-id"} {
		fi, err := os.Stat(d + "/" + f)
		if err != nil || fi.Mode().Perm() != 0o644 {
			t.Errorf("%s: %v %v", f, fi, err)
		}
	}
	if p, _ := os.ReadFile(d + "/passwd"); !strings.HasPrefix(string(p), "root:x:0:0:") {
		t.Errorf("passwd wasn't rewritten: %q", p)
	}
	if entries, _ := os.ReadDir(d); len(entries) != 3 {
		t.Errorf("Left behind: %v", entries)
	}
}

// A value ">target" makes a link, "/" a directory
func writeFiles(t *testing.T, d string, files map[string]string) {
	for name, data := range files {
		var err error
		if target, ok := strings.CutPrefix(data, ">"); ok {
			err = os.Symlink(target, d+"/"+name)
		} else if data == "/" {
			err = os.Mkdir(d+"/"+name, 0o755)
		} else {
			err = os.WriteFile(d+"/"+name, []byte(data), 0o644)
		}
		if err != nil {
			t.Fatal(err)
		}
	}
}

// L10: the file comes from the deepest bind that holds it, below one left out for a missing source, the rest of the
// path walked in its source; a tmpfs holds none; a link anywhere in the source is not read, at the last name either
func TestReadInside(t *testing.T) {
	d := t.TempDir()
	writeFiles(t, d, map[string]string{"etc": "/", "deep": "/", "secret": "s"})
	writeFiles(t, d, map[string]string{"etc/hostname": "outer\n", "deep/hostname": "inner\n", "etc/link": ">" + d + "/secret",
		"midlink": ">" + d + "/etc"})
	bind := func(src, dest, missing string) attach.Mount {
		return attach.Mount{Type: attach.TypeBind, Source: src, Dest: dest, Missing: missing}
	}
	for _, c := range []struct {
		name   string
		mounts []attach.Mount
		path   string
		want   string
		err    string
	}{
		{"deepest", []attach.Mount{bind(d+"/etc", "/etc", ""), bind(d+"/deep/hostname", "/etc/hostname", "")},
			"/etc/hostname", "inner\n", ""},
		{"skipped", []attach.Mount{bind(d+"/etc", "/etc", ""), bind(d+"/gone", "/etc/hostname", attach.MissingSkip)},
			"/etc/hostname", "outer\n", ""},
		{"tmpfs", []attach.Mount{bind(d+"/etc", "/etc", ""), {Type: attach.TypeTmpfs, Dest: "/etc/x"}},
			"/etc/x/hostname", "", "lies in a tmpfs"},
		{"none", []attach.Mount{bind(d+"/etc", "/etc", "")}, "/srv/hostname", "", "No mount puts"},
		{"leaf link", []attach.Mount{bind(d+"/etc/link", "/etc/machine-id", "")}, "/etc/machine-id", "", "is a link, which the sandbox resolves"},
		{"leaf link below", []attach.Mount{bind(d+"/etc", "/etc", "")}, "/etc/link", "", "is a link, which the sandbox resolves"},
		{"middle link", []attach.Mount{bind(d+"/midlink", "/etc", "")}, "/etc/hostname", "", "is a link"},
	} {
		got, err := readInside(&attach.List{Mounts: c.mounts}, c.path)
		if c.err == "" && (err != nil || string(got) != c.want) {
			t.Errorf("%s: %q %v, want %q", c.name, got, err, c.want)
		}
		if c.err != "" && (err == nil || !strings.Contains(err.Error(), c.err)) {
			t.Errorf("%s: %q %v, want an error with %q", c.name, got, err, c.err)
		}
	}
}

// The first line that isn't empty or a comment, a hostname by the rules of systemd; the machine id 32 lowercase hex
// digits
func TestIdentityIn(t *testing.T) {
	d := t.TempDir()
	list := func(file, data string) *attach.List {
		writeFiles(t, d, map[string]string{file: data})
		return &attach.List{Mounts: []attach.Mount{{Type: attach.TypeBind, Source: d + "/" + file, Dest: "/etc/" + file}}}
	}
	for i, c := range []struct{ data, want string }{
		{"# a comment\n\n  box.example  \nnext\n", "box.example"},
		{"bad name\n", ""},
		{strings.Repeat("a", 65) + "\n", ""},
		{"# only\n", ""},
	} {
		os.Remove(d + "/hostname")
		got, err := hostnameIn(list("hostname", c.data))
		if got != c.want || (c.want == "") != (err != nil) {
			t.Errorf("%d: %q %v, want %q", i, got, err, c.want)
		}
	}
	for i, c := range []struct{ data, want string }{
		{"0123456789abcdef0123456789abcdef\n", "0123456789abcdef0123456789abcdef"},
		{"0123456789ABCDEF0123456789ABCDEF\n", ""},
		{"../../../../etc\n", ""},
	} {
		os.Remove(d + "/machine-id")
		got, err := machineIDIn(list("machine-id", c.data))
		if got != c.want || (c.want == "") != (err != nil) {
			t.Errorf("%d: %q %v, want %q", i, got, err, c.want)
		}
	}
}

// A hostname that can't be read refuses the launch, naming /etc/hostname and what it found there
func TestIdentityArgsHostname(t *testing.T) {
	d := t.TempDir()
	writeFiles(t, d, map[string]string{"good": "box\n", "bad": "bad name\n", "link": ">" + d + "/good"})
	for _, c := range []struct{ src, want, err string }{
		{"good", "box", ""},
		{"bad", "", `/etc/hostname holds "bad name"`},
		{"link", "", "/etc/hostname: " + d + "/link is a link"},
		{"", "", "No mount puts /etc/hostname"},
	} {
		l := &attach.List{}
		if c.src != "" {
			l.Mounts = []attach.Mount{{Type: attach.TypeBind, Source: d + "/" + c.src, Dest: "/etc/hostname"}}
		}
		args, err := identityArgs(l, &hostUnits{})
		if c.err == "" && (err != nil || strings.Join(args, " ") != "--hostname "+c.want) {
			t.Errorf("%s: %q %v", c.src, args, err)
		}
		if c.err != "" && (err == nil || !strings.Contains(err.Error(), c.err)) {
			t.Errorf("%s: %q %v, want an error with %q", c.src, args, err, c.err)
		}
	}
}

// The journal folders of the host only with the journal of the host, the folder inside named after the machine id of the sandbox
func TestIdentityArgsJournal(t *testing.T) {
	d := t.TempDir()
	own := "0123456789abcdef0123456789abcdef"
	writeFiles(t, d, map[string]string{"hostname": "box\n", "machine-id": own + "\n", "host-id": "fedcba9876543210fedcba9876543210\n"})
	prev := hostMachineID
	hostMachineID = d + "/host-id"
	defer func() { hostMachineID = prev }()
	l := &attach.List{Mounts: []attach.Mount{{Type: attach.TypeBind, Source: d + "/hostname", Dest: "/etc/hostname"},
		{Type: attach.TypeBind, Source: d + "/machine-id", Dest: "/etc/machine-id"}}}
	src, dst := "/var/log/journal/fedcba9876543210fedcba9876543210", "/var/log/journal/"+own
	for _, c := range []struct {
		units hostUnits
		want  string
	}{
		{hostUnits{Journal: "box", Sandbox: "box_sandbox"}, "--hostname box --ro-bind " + src + ".box_sandbox " + dst +
			" --ro-bind-try " + src + ".box " + dst + ".box"},
		{hostUnits{Journal: "box"}, "--hostname box"},
	} {
		args, err := identityArgs(l, &c.units)
		if got := strings.Join(args, " "); err != nil || got != c.want {
			t.Errorf("%+v: %q %v, want %q", c.units, got, err, c.want)
		}
	}
	// The output of the app reaches the launcher through that journal alone
	writeFiles(t, d, map[string]string{"machine-id": "not an id\n"})
	if args, err := identityArgs(l, &hostUnits{Journal: "box", Sandbox: "box_sandbox"}); err == nil {
		t.Errorf("Without a machine id: %q", args)
	}
}

// Only the files named are written, each at its own path, with the folders above it made
func TestWriteIdentitySome(t *testing.T) {
	d := t.TempDir()
	files := map[string]string{"passwd": filepath.Join(d, "a/b/pw"), "group": filepath.Join(d, "c/gr")}
	if err := writeIdentity(files, "/bin/sh", account{Name: "user", Home: "/home/user"}); err != nil {
		t.Fatal(err)
	}
	var found []string
	filepath.WalkDir(d, func(path string, e os.DirEntry, err error) error {
		if err == nil && !e.IsDir() {
			found = append(found, strings.TrimPrefix(path, d+"/"))
		}
		return nil
	})
	if strings.Join(found, " ") != "a/b/pw c/gr" {
		t.Errorf("Written: %q", found)
	}
	if pw, _ := os.ReadFile(files["passwd"]); !strings.Contains(string(pw), "\nuser:x:") {
		t.Errorf("passwd: %q", pw)
	}
	if gr, _ := os.ReadFile(files["group"]); !strings.HasPrefix(string(gr), "root:x:0:\n") {
		t.Errorf("group: %q", gr)
	}
}
