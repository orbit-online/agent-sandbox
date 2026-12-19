package mounts

import (
	"fmt"
	"path/filepath"
	"strings"

	"github.com/orbit-online/agent-sandbox/internal/denied"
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

// Lexical: the clone opens the path without following a link or crossing a mount beneath the root, so the path checked
// is the object cloned
func CheckSource(sources []Source, rule denied.Rule, src string, ro bool) (root, rel string, err error) {
	if !filepath.IsAbs(src) {
		return "", "", fmt.Errorf("Not an absolute path: %q", src)
	}
	src = filepath.Clean(src)
	if err := rule.Refusal(src); err != nil {
		return "", "", err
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
