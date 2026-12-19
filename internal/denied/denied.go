// Package denied is the one rule for what no sandbox may reach, for the sources of a launcher's binds and of the
// broker's grants alike, as the module's sourceRefusal applies it to the binds it writes
package denied

import (
	"fmt"
	"path/filepath"
	"regexp"
	"strings"
)

// Rule is what the rule needs to know of a sandbox: the folder every sandbox keeps its state dir in, the state dir of
// this one, and the name of the launchers' dir in $XDG_RUNTIME_DIR
type Rule struct {
	StateRoot  string `json:"stateRoot"`
	StateDir   string `json:"stateDir"`
	RuntimeDir string `json:"runtimeDir"`
}

func clean(p string) bool { return filepath.IsAbs(p) && filepath.Clean(p) == p }

// holds reports whether path a is b or lies above it
func holds(a, b string) bool { return a == b || strings.HasPrefix(b, strings.TrimSuffix(a, "/")+"/") }

// Check refuses a rule the checks couldn't apply as written
func (r Rule) Check() error {
	for _, p := range []string{r.StateRoot, r.StateDir} {
		if !clean(p) {
			return fmt.Errorf("%q isn't a clean absolute path", p)
		}
	}
	if r.StateDir == r.StateRoot || filepath.Dir(r.StateDir) != r.StateRoot {
		return fmt.Errorf("The state dir %s isn't directly in the state root %s", r.StateDir, r.StateRoot)
	}
	if r.RuntimeDir == "" || r.RuntimeDir == "." || r.RuntimeDir == ".." || strings.Contains(r.RuntimeDir, "/") {
		return fmt.Errorf("runtimeDir %q isn't a name", r.RuntimeDir)
	}
	return nil
}

// Refusal says why no sandbox may reach src, nil if one may. On the path alone: opened without following a link, src
// is the object at that path, and only a mount of the host's own, aliasing one of these, gets around it
func (r Rule) Refusal(src string) error {
	if !clean(src) {
		return fmt.Errorf("The source %q isn't a clean absolute path", src)
	}
	if holds("/proc", src) || holds("/var/run", src) {
		return fmt.Errorf("The source is %s, which is /proc or /var/run or lies in one, where every path of the host "+
			"has another name; no sandbox may reach those", src)
	}
	runtime := regexp.MustCompile(`^/run/user/[^/]+(/(\.flatpak|` + regexp.QuoteMeta(r.RuntimeDir) + `)(/.*)?)?$`)
	if src == "/" || src == "/run" || src == "/run/user" || runtime.MatchString(src) {
		return fmt.Errorf("The source is %s, which holds $XDG_RUNTIME_DIR or lies in its .flatpak or %s dir; no "+
			"sandbox may reach those", src, r.RuntimeDir)
	}
	for _, s := range r.states() {
		if holds(src, s.root) || holds(s.root, src) && !holds(s.dir, src) {
			return fmt.Errorf("The source is %s, which holds the launchers' state dirs or lies in another "+
				"launcher's; no sandbox may reach those", src)
		}
	}
	return nil
}

type state struct{ root, dir string }

// states is the state root and dir as written, and as the host resolves them where that differs
func (r Rule) states() []state {
	out := []state{{r.StateRoot, r.StateDir}}
	root, err := filepath.EvalSymlinks(r.StateRoot)
	if err != nil {
		return out
	}
	dir, err := filepath.EvalSymlinks(r.StateDir)
	if err != nil {
		dir = filepath.Join(root, filepath.Base(r.StateDir))
	}
	if root != r.StateRoot || dir != r.StateDir {
		out = append(out, state{root, dir})
	}
	return out
}
