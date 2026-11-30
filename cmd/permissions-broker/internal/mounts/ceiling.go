package mounts

import (
	"fmt"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"
)

// Source is a source of permissions.folders, the folders ceiling: it, or a folder beneath it, may be granted. Its path
// may hold one *, which stands for any part of one name, but not a leading dot unless the pattern has one, as in the
// shell
type Source struct {
	Path string `json:"path"`
	RW   bool   `json:"rw"`
}

// CheckSources validates the ceiling from the config: clean absolute paths, each with at most one * and no ? or [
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

// CheckSource finds the ceiling root src lies beneath and whether it may be read-write: the part of src a source
// matches, the longest deciding, then a source without a * over one with, then read-only over read-write.
// Lexical, as are the denied directories it refuses: clone-tree then opens the path without following links or
// crossing mounts, so the path checked is the one cloned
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

// better: of two sources matching the same root, one without a * wins, then a read-only one
func better(s, than Source) bool {
	glob, thanGlob := strings.Contains(s.Path, "*"), strings.Contains(than.Path, "*")
	if glob != thanGlob {
		return !glob
	}
	return !s.RW && than.RW
}

// matchRoot is the part of src, a clean absolute path, that pattern matches name by name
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

// names splits a clean absolute path into its names, none for /
func names(p string) []string {
	if p == "/" {
		return nil
	}
	return strings.Split(p[1:], "/")
}

// CheckDenied validates the denied directories from the config: absolute, non-empty after the environment's
// expansion, and as the system resolves them: a source is opened without following links, so only a path without
// any compares against them
func CheckDenied(denied []string) ([]string, error) {
	out := make([]string, 0, len(denied))
	for _, d := range denied {
		if !filepath.IsAbs(d) {
			return nil, fmt.Errorf("Denied directory %q isn't an absolute path (an unset variable?)", d)
		}
		if real, err := filepath.EvalSymlinks(d); err == nil {
			d = real
		}
		out = append(out, filepath.Clean(d))
	}
	return out, nil
}

// openSource opens rel beneath root as a grant's source: root without following any link, rel beneath it without
// following links or crossing mounts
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
