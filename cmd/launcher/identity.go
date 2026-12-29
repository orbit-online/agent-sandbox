package main

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/user"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/attach"
	"github.com/orbit-online/agent-sandbox/internal/nofollow"
)

type account struct {
	Name string `json:"name"`
	Home string `json:"home"`
}

func writeIdentity(files map[string]string, shell string, as account) error {
	for _, path := range files {
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			return fmt.Errorf("Making %s: %w", filepath.Dir(path), err)
		}
	}
	if path, ok := files["machine-id"]; ok {
		if err := newMachineID(path); err != nil {
			return err
		}
	}
	u, err := user.Current()
	if err != nil {
		return err
	}
	gids, err := u.GroupIds()
	if err != nil {
		return fmt.Errorf("The groups of %s: %w", u.Username, err)
	}
	var groups []*user.Group
	for _, gid := range gids {
		g, err := user.LookupGroupId(gid)
		if err != nil {
			return fmt.Errorf("The group %s of %s: %w", gid, u.Username, err)
		}
		groups = append(groups, g)
	}
	passwd, group := accounts(u, groups, as, shell)
	for name, text := range map[string]string{"passwd": passwd, "group": group} {
		path, ok := files[name]
		if !ok {
			continue
		}
		if err := replaceFile(path, text); err != nil {
			return err
		}
	}
	return nil
}

// A version 4 UUID, as machine-id(5) asks, renamed into place: a crash leaves no empty or partial id for later launches
// to keep
func newMachineID(path string) error {
	id := make([]byte, 16)
	rand.Read(id)
	id[6] = id[6]&0x0f | 0x40
	id[8] = id[8]&0x3f | 0x80
	tmp, err := writeTemp(path, hex.EncodeToString(id)+"\n")
	if err != nil {
		return err
	}
	defer os.Remove(tmp)
	err = unix.Renameat2(unix.AT_FDCWD, tmp, unix.AT_FDCWD, path, unix.RENAME_NOREPLACE)
	if err != nil && !errors.Is(err, unix.EEXIST) {
		return fmt.Errorf("Writing the machine id %s: %w", path, err)
	}
	return nil
}

func accounts(u *user.User, groups []*user.Group, as account, shell string) (string, string) {
	passwd := fmt.Sprintf("root:x:0:0::/root:%s\n%s:x:%s:%s::%s:%s\nnobody:x:65534:65534::/var/empty:/run/current-system/sw/bin/nologin\n",
		shell, as.Name, u.Uid, u.Gid, as.Home, shell)
	group := "root:x:0:\n"
	seen := map[string]bool{"0": true, "65534": true}
	for _, g := range groups {
		if seen[g.Gid] {
			continue
		}
		seen[g.Gid] = true
		members := as.Name
		if g.Gid == u.Gid {
			members = ""
		}
		name := g.Name
		if name == u.Username {
			name = as.Name
		}
		group += fmt.Sprintf("%s:x:%s:%s\n", name, g.Gid, members)
	}
	return passwd, group + "nogroup:x:65534:\n"
}

func replaceFile(path, data string) error {
	tmp, err := writeTemp(path, data)
	if err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		os.Remove(tmp)
		return fmt.Errorf("Writing %s: %w", path, err)
	}
	return nil
}

func writeTemp(path, data string) (string, error) {
	f, err := os.CreateTemp(filepath.Dir(path), "."+filepath.Base(path)+".*")
	if err != nil {
		return "", fmt.Errorf("Writing %s: %w", path, err)
	}
	_, err = f.WriteString(data)
	err = errors.Join(err, f.Chmod(0o644), f.Close())
	if err != nil {
		os.Remove(f.Name())
		return "", fmt.Errorf("Writing %s: %w", path, err)
	}
	return f.Name(), nil
}

var hostnameRe = regexp.MustCompile(`^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*$`)

// As systemd reads it: the first line that isn't empty or a comment
func hostnameIn(l *attach.List) (string, error) {
	data, err := readInside(l, "/etc/hostname")
	if err != nil {
		return "", err
	}
	for line := range strings.SplitSeq(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if len(line) > 64 || !hostnameRe.MatchString(line) {
			return "", fmt.Errorf("/etc/hostname holds %q, which isn't a hostname", line)
		}
		return line, nil
	}
	return "", errors.New("/etc/hostname holds no hostname")
}

var machineIDRe = regexp.MustCompile(`^[0-9a-f]{32}$`)

func machineIDIn(l *attach.List) (string, error) {
	data, err := readInside(l, "/etc/machine-id")
	if err != nil {
		return "", err
	}
	id := strings.TrimSpace(string(data))
	if !machineIDRe.MatchString(id) {
		return "", fmt.Errorf("/etc/machine-id holds %q, not 32 lowercase hex digits", id)
	}
	return id, nil
}

// L10: by the link rule of the attach, so what the sandbox gets is what the file at the source holds. A link before the
// last name fails, one at the last name, which the sandbox resolves itself, isn't read
func readInside(l *attach.List, path string) ([]byte, error) {
	var holding []attach.Mount
	for _, m := range l.Mounts {
		if m.Dest == path || strings.HasPrefix(path, m.Dest+"/") {
			holding = append(holding, m)
		}
	}
	slices.SortFunc(holding, func(a, b attach.Mount) int { return len(b.Dest) - len(a.Dest) })
	for _, m := range holding {
		if m.Type != attach.TypeBind {
			return nil, fmt.Errorf("%s lies in a %s", path, m.Type)
		}
		if _, err := os.Lstat(m.Source); m.Missing == attach.MissingSkip && errors.Is(err, fs.ErrNotExist) {
			continue
		}
		data, err := readNoFollow(filepath.Join(m.Source, strings.TrimPrefix(path, m.Dest)))
		if err != nil {
			return nil, fmt.Errorf("Reading %s: %w", path, err)
		}
		return data, nil
	}
	return nil, fmt.Errorf("No mount puts %s in the sandbox", path)
}

func readNoFollow(path string) ([]byte, error) {
	root, err := nofollow.Root()
	if err != nil {
		return nil, err
	}
	defer unix.Close(root)
	at, err := nofollow.Open(root, path, nil)
	if err != nil {
		return nil, err
	}
	defer unix.Close(at)
	var st unix.Stat_t
	if err := unix.Fstat(at, &st); err != nil {
		return nil, err
	}
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFREG:
	case unix.S_IFLNK:
		return nil, fmt.Errorf("%s is a link, which the sandbox resolves itself", path)
	default:
		return nil, fmt.Errorf("%s isn't a file", path)
	}
	f, err := os.Open(fmt.Sprintf("/proc/self/fd/%d", at))
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return io.ReadAll(io.LimitReader(f, 4096))
}

var hostMachineID = "/etc/machine-id"

// journalctl takes the folder named after the machine id it reads as the journal of the machine, here the namespace of
// the sandbox, and the host side by its name; both are missing until the tmpfiles rules of the NixOS module ran. Bound
// only with the journal of the host, as their entries carry the hostname and machine id of the host. The output of
// the app reaches the launcher through the namespace of the sandbox, so the launch needs that one
func identityArgs(l *attach.List, u *hostUnits) ([]string, error) {
	name, err := hostnameIn(l)
	if err != nil {
		return nil, fmt.Errorf("The sandbox has no hostname: %w", err)
	}
	args := []string{"--hostname", name}
	if u.Journal == "" || u.Sandbox == "" {
		return args, nil
	}
	host, err := os.ReadFile(hostMachineID)
	if err != nil {
		return nil, fmt.Errorf("The journal of the sandbox: %w", err)
	}
	own, err := machineIDIn(l)
	if err != nil {
		return nil, fmt.Errorf("The journal of the sandbox: %w", err)
	}
	src, dst := "/var/log/journal/"+strings.TrimSpace(string(host)), "/var/log/journal/"+own
	return append(args, "--ro-bind", src+"."+u.Sandbox, dst, "--ro-bind-try", src+"."+u.Journal, dst+"."+u.Journal), nil
}
