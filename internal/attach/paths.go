package attach

import (
	"fmt"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/nofollow"
)

// holds reports whether path a is b or lies above it
func holds(a, b string) bool { return a == b || strings.HasPrefix(b, strings.TrimSuffix(a, "/")+"/") }

// refused applies the module's sourceRefusal to src, and to the state dirs as the host resolves them too. On the path
// alone: opened without following a link, src is the object at that path, and only a mount of the host's own, aliasing
// one of these, gets around it
func (l *List) refused(src string) error {
	resolved := func(paths []string) []string {
		out := slices.Clone(paths)
		for _, p := range paths {
			if r, err := filepath.EvalSymlinks(p); err == nil && r != p {
				out = append(out, r)
			}
		}
		return out
	}
	stateDirs, own := resolved(l.StateDirs), resolved(l.Own)
	runtime := regexp.MustCompile(`^/run/user/[^/]+(/(\.flatpak|` + regexp.QuoteMeta(l.RuntimeDir) + `)(/.*)?)?$`)
	if holds("/proc", src) || holds("/var/run", src) || slices.Contains([]string{"/", "/run", "/run/user"}, src) ||
		runtime.MatchString(src) {
		return fmt.Errorf("The source is %s, the user's runtime dir or what holds it, or where every path of the host "+
			"has another name; no sandbox may reach those", src)
	}
	for _, d := range stateDirs {
		if holds(src, d) || holds(d, src) && !slices.ContainsFunc(own, func(o string) bool { return holds(o, src) }) {
			return fmt.Errorf("The source is %s, which holds or lies in a launcher's state dir; no sandbox may reach "+
				"those", src)
		}
	}
	return nil
}

// walk opens dest in M2 from its root (NoLinkDest, L15). With create, it makes what is missing: directories, and the
// last name as a file unless dir
func walk(root int, dest string, create, dir bool) (int, error) {
	var mk nofollow.Make
	if create {
		mk = func(at int, name string, last bool) error {
			if !last || dir {
				return unix.Mkdirat(at, name, 0o755)
			}
			f, err := unix.Openat2(at, name, &unix.OpenHow{Flags: unix.O_CREAT | unix.O_EXCL | unix.O_WRONLY |
				unix.O_CLOEXEC, Mode: 0o644, Resolve: unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_BENEATH})
			if err == nil {
				unix.Close(f)
			}
			return err
		}
	}
	fd, err := nofollow.Open(root, dest, mk)
	if err != nil {
		return -1, fmt.Errorf("The mount point: %w", err)
	}
	return fd, nil
}
