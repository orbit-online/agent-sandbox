package denied

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestRefusal(t *testing.T) {
	r := Rule{StateRoot: "/home/u/.local/share", StateDir: "/home/u/.local/share/app", RuntimeDir: "agent-sandbox"}
	for src, want := range map[string]string{
		"/proc":                              "/proc or /var/run",
		"/proc/1/root":                       "/proc or /var/run",
		"/var/run":                           "/proc or /var/run",
		"/var/run/user/1000":                 "/proc or /var/run",
		"/":                                  "$XDG_RUNTIME_DIR",
		"/run":                               "$XDG_RUNTIME_DIR",
		"/run/user":                          "$XDG_RUNTIME_DIR",
		"/run/user/1000":                     "$XDG_RUNTIME_DIR",
		"/run/user/1000/.flatpak":            "$XDG_RUNTIME_DIR",
		"/run/user/1000/.flatpak/x":          "$XDG_RUNTIME_DIR",
		"/run/user/1000/agent-sandbox":       "$XDG_RUNTIME_DIR",
		"/run/user/1000/agent-sandbox/app/s": "$XDG_RUNTIME_DIR",
		"/home":                              "state dirs",
		"/home/u/.local/share":               "state dirs",
		"/home/u/.local/share/other":         "state dirs",
		"/home/u/.local/share/other/home":    "state dirs",
		"/home/u/.local/share/app-x":         "state dirs",
		"/home/u/../u":                       "clean",
		"home/u":                             "clean",
		"/home/u/.local/share/app":           "",
		"/home/u/.local/share/app/home/.ssh": "",
		"/home/u/.local":                     "state dirs",
		"/home/u/Workspace":                  "",
		"/run/user/1000/bus":                 "",
		"/run/user/1000/agent-sandboxes":     "",
		"/run/current-system":                "",
		"/var/lib":                           "",
		"/procs":                             "",
	} {
		err := r.Refusal(src)
		if want == "" && err != nil || want != "" && (err == nil || !strings.Contains(err.Error(), want)) {
			t.Errorf("%s: %v, want %q", src, err, want)
		}
	}
}

// The rule holds for the state root and dir as the host resolves them: a source beneath the link's target is refused
// but in the sandbox's own state dir
func TestRefusalResolved(t *testing.T) {
	d := t.TempDir()
	for _, p := range []string{"real/app", "real/other"} {
		if err := os.MkdirAll(filepath.Join(d, p), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(filepath.Join(d, "real"), filepath.Join(d, "share")); err != nil {
		t.Fatal(err)
	}
	for _, dir := range []string{"app", "missing"} {
		r := Rule{StateRoot: d + "/share", StateDir: d + "/share/" + dir, RuntimeDir: "agent-sandbox"}
		if err := r.Refusal(d + "/real/other"); err == nil {
			t.Errorf("%s: another state dir through the resolved root", dir)
		}
		if err := r.Refusal(d); err == nil {
			t.Errorf("%s: what holds the resolved root", dir)
		}
		if err := r.Refusal(d + "/real/" + dir + "/home"); err != nil {
			t.Errorf("%s: its own state dir through the resolved root: %v", dir, err)
		}
	}
}

func TestCheck(t *testing.T) {
	ok := Rule{StateRoot: "/s", StateDir: "/s/app", RuntimeDir: "agent-sandbox"}
	if err := ok.Check(); err != nil {
		t.Error(err)
	}
	for _, bad := range []Rule{
		{StateRoot: "", StateDir: "/s/app", RuntimeDir: "x"},
		{StateRoot: "s", StateDir: "s/app", RuntimeDir: "x"},
		{StateRoot: "/s/", StateDir: "/s/app", RuntimeDir: "x"},
		{StateRoot: "/s", StateDir: "/s/app/", RuntimeDir: "x"},
		{StateRoot: "/s", StateDir: "/s", RuntimeDir: "x"},
		{StateRoot: "/s", StateDir: "/s/a/b", RuntimeDir: "x"},
		{StateRoot: "/s", StateDir: "/t/app", RuntimeDir: "x"},
		{StateRoot: "/s", StateDir: "/s/app", RuntimeDir: ""},
		{StateRoot: "/s", StateDir: "/s/app", RuntimeDir: "a/b"},
		{StateRoot: "/s", StateDir: "/s/app", RuntimeDir: ".."},
	} {
		if err := bad.Check(); err == nil {
			t.Errorf("Accepted %+v", bad)
		}
	}
}
