package mounts

import (
	"fmt"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"
)

// Source is an entry of permissions.folders
type Source struct {
	Path string `json:"path"`
	RW   bool   `json:"rw"`
}

func CheckSources(sources []Source) error {
	for _, s := range sources {
		if !filepath.IsAbs(s.Path) || filepath.Clean(s.Path) != s.Path {
			return fmt.Errorf("Folder %q isn't a clean absolute path", s.Path)
		}
		if strings.Count(s.Path, "*") > 1 || strings.ContainsAny(s.Path, "?[") {
			return fmt.Errorf("Folder %q has more than one * or a ? or [", s.Path)
		}
	}
	return nil
}

// Lexical: the clone opens the path without following links or crossing mounts, so the path checked is the path
// cloned
func CheckSource(sources []Source, denied []string, src string, ro bool) (root, rel string, err error) {
	if !filepath.IsAbs(src) {
		return "", "", fmt.Errorf("Not an absolute path: %q", src)
	}
	src = filepath.Clean(src)
	for _, d := range denied {
		if src == d || strings.HasPrefix(src, d+"/") || strings.HasPrefix(d, strings.TrimSuffix(src, "/")+"/") {
			return "", "", fmt.Errorf("%s is never granted", src)
		}
	}
	var best *Source
	for i, s := range sources {
		r, ok := matchRoot(s.Path, src)
		if !ok {
			continue
		}
		if best == nil || len(r) > len(root) || len(r) == len(root) && better(s, *best) {
			best, root = &sources[i], r
		}
	}
	if best == nil {
		return "", "", fmt.Errorf("%s isn't beneath anything the ceiling allows", src)
	}
	if !ro && !best.RW {
		return "", "", fmt.Errorf("%s may only be granted read-only", src)
	}
	rel, _ = filepath.Rel(root, src)
	return root, rel, nil
}

func better(s, than Source) bool {
	glob, thanGlob := strings.Contains(s.Path, "*"), strings.Contains(than.Path, "*")
	if glob != thanGlob {
		return !glob
	}
	return !s.RW && than.RW
}

func matchRoot(pattern, src string) (string, bool) {
	ps, ss := names(filepath.Clean(pattern)), names(src)
	if len(ps) > len(ss) {
		return "", false
	}
	for i, p := range ps {
		pre, suf, glob := strings.Cut(p, "*")
		n := ss[i]
		if !glob && n != p || glob && (len(n) < len(pre)+len(suf) || !strings.HasPrefix(n, pre) ||
			!strings.HasSuffix(n, suf) || pre == "" && strings.HasPrefix(n, ".")) {
			return "", false
		}
	}
	return "/" + strings.Join(ss[:len(ps)], "/"), true
}

func names(p string) []string {
	if p == "/" {
		return nil
	}
	return strings.Split(p[1:], "/")
}

func CheckDenied(denied []string) ([]string, error) {
	out := make([]string, 0, len(denied))
	for _, d := range denied {
		if !filepath.IsAbs(d) {
			return nil, fmt.Errorf("Denied directory %q isn't an absolute path (an unset variable?)", d)
		}
		// A source is opened without following links, so only a path without any compares against it
		if real, err := filepath.EvalSymlinks(d); err == nil {
			d = real
		}
		out = append(out, filepath.Clean(d))
	}
	return out, nil
}

// No link anywhere: the sandbox can plant one under a ceiling root that leads to what only the daemon can read
func openSource(root, rel string) (int, error) {
	noLinks := uint64(unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_NO_MAGICLINKS)
	rootFd, err := unix.Openat2(unix.AT_FDCWD, root, &unix.OpenHow{
		Flags: unix.O_PATH | unix.O_DIRECTORY | unix.O_CLOEXEC, Resolve: noLinks})
	if err != nil {
		return -1, fmt.Errorf("Open %s, which must be reached without links: %w", root, err)
	}
	defer unix.Close(rootFd)
	fd, err := unix.Openat2(rootFd, rel, &unix.OpenHow{
		Flags: unix.O_PATH | unix.O_CLOEXEC, Resolve: noLinks | unix.RESOLVE_BENEATH | unix.RESOLVE_NO_XDEV})
	if err != nil {
		return -1, fmt.Errorf("Open %s beneath %s without links or crossing mounts: %w", rel, root, err)
	}
	return fd, nil
}
