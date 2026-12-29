// Package hostsock is what a host socket may not be, reaching one without links, and the addresses the sandbox reaches
// them at. Splicing hands a host socket the standing of the host user, unsandboxed, so the sockets known to give more
// than their own service are refused. What else a socket gives is the responsibility of the config
package hostsock

import (
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// Segment patterns. /proc holds aliases of any path, /var/run is one of /run
func refusedRoots(run string) []string {
	roots := []string{"/proc", "/run/dbus", "/var/run"}
	for _, own := range []string{"bus", "systemd", "at-spi", ".dbus-proxy", "dbus-*", "agent-sandbox", ".flatpak",
		"nixpak-*"} {
		roots = append(roots, run+"/"+own)
	}
	for _, env := range []string{"DBUS_SESSION_BUS_ADDRESS", "DBUS_SYSTEM_BUS_ADDRESS"} {
		for _, part := range strings.Split(os.Getenv(env), ";") {
			if _, p, ok := strings.Cut(part, "path="); ok && filepath.IsAbs(p) {
				roots = append(roots, filepath.Clean(strings.Split(p, ",")[0]))
			}
		}
	}
	return roots
}

func segments(path string) []string { return strings.Split(path, "/") }

func beneath(p, root []string) bool {
	if len(p) < len(root) {
		return false
	}
	for i, r := range root {
		if ok, _ := filepath.Match(r, p[i]); !ok {
			return false
		}
	}
	return true
}

func runtimeDir() (string, error) {
	run := os.Getenv("XDG_RUNTIME_DIR")
	if !filepath.IsAbs(run) {
		return "", errors.New("$XDG_RUNTIME_DIR isn't set: no host socket can be checked")
	}
	return filepath.Clean(run), nil
}

func normal(path string) error {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path {
		return fmt.Errorf("%q isn't a clean absolute path (an unset variable, . or ..?)", path)
	}
	return nil
}

func Refused(path string) error {
	run, err := runtimeDir()
	if err != nil {
		return err
	}
	if err := normal(path); err != nil {
		return err
	}
	p := segments(path)
	if beneath(segments(run), p) {
		return fmt.Errorf("%s is or holds $XDG_RUNTIME_DIR", path)
	}
	for _, root := range refusedRoots(run) {
		if beneath(p, segments(root)) {
			return fmt.Errorf("%s is refused: beneath %s, a bus, /proc or the launchers' own", path, root)
		}
	}
	return nil
}

// Refused when the part before the * is refused, or is a prefix of a refused root or of $XDG_RUNTIME_DIR, where the
// * could fall within it. The matches are checked again one by one
func RefusedGlob(glob string) error {
	run, err := runtimeDir()
	if err != nil {
		return err
	}
	if err := normal(glob); err != nil {
		return err
	}
	p := segments(glob)
	i := 0
	for i < len(p) && !strings.Contains(p[i], "*") {
		i++
	}
	literal := p[:i]
	for _, root := range append(refusedRoots(run), run) {
		r := segments(root)
		if root != run && beneath(literal, r) || len(literal) < len(r) && beneath(literal, r[:len(literal)]) {
			return fmt.Errorf("instances %s could match beneath %s, a bus, /proc or the launchers' own", glob, root)
		}
	}
	return nil
}

// A link planted at the path or above it, now or later, isn't followed, so what is refused is checked on the path
// opened
func openHostSocket(path string) (int, error) {
	if err := Refused(path); err != nil {
		return -1, err
	}
	fd, err := unix.Openat2(unix.AT_FDCWD, path, &unix.OpenHow{Flags: unix.O_PATH | unix.O_NOFOLLOW | unix.O_CLOEXEC,
		Resolve: unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_NO_MAGICLINKS})
	if err != nil {
		return -1, fmt.Errorf("Opening %s without links: %w", path, err)
	}
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil || st.Mode&unix.S_IFMT != unix.S_IFSOCK {
		unix.Close(fd)
		return -1, fmt.Errorf("%s isn't a socket", path)
	}
	return fd, nil
}

// IsSocket reports whether path is a socket the broker would connect to
func IsSocket(path string) bool {
	fd, err := openHostSocket(path)
	if err != nil {
		return false
	}
	unix.Close(fd)
	return true
}

// A test hook
var hostOpened = func() {}

// Through the fd opened for the check: the inode checked is the one connected to
func Dial(path string, timeout time.Duration) (*net.UnixConn, error) {
	fd, err := openHostSocket(path)
	if err != nil {
		return nil, err
	}
	defer unix.Close(fd)
	hostOpened()
	conn, err := net.DialTimeout("unix", fmt.Sprintf("/proc/self/fd/%d", fd), timeout)
	if err != nil {
		return nil, err
	}
	return conn.(*net.UnixConn), nil
}
