package attach

import (
	"os"
	"strconv"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/denied"
)

// A bind with missing skip is left out when nothing is at its source, never when a link lies in the middle of its path
// or the rule refuses it
func TestAttachMissingSkip(t *testing.T) {
	d := fixture(t, "w/", "w/gone>$D/missing", "state/other/s", "here/h")
	rule := denied.Rule{StateRoot: d + "/state", StateDir: d + "/state/app", RuntimeDir: "agent-sandbox"}
	pid := held(t, t.TempDir())
	if err := into(t, pid, &List{Rule: rule, Mounts: []Mount{
		{Type: TypeBind, Source: d + "/missing", Dest: "/m", Missing: MissingSkip},
		{Type: TypeBind, Source: d + "/here", Dest: "/here", Missing: MissingSkip}}}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat("/proc/" + strconv.Itoa(pid) + "/root/m"); err == nil {
		t.Error("A skipped bind has a mount point")
	}
	if read(pid, "/here/h") != "here/h" {
		t.Error("A bind whose source exists isn't attached")
	}
	for _, c := range []struct{ src, want string }{
		{"/w/gone/x", "w/gone is a link"},
		{"/state/other", "another launcher's"},
	} {
		l := &List{Rule: rule, Mounts: []Mount{{Type: TypeBind, Source: d + c.src, Dest: "/m", Missing: MissingSkip}}}
		if err := into(t, held(t, t.TempDir()), l); err == nil || !strings.Contains(err.Error(), c.want) {
			t.Errorf("%s: %v, want %q", c.src, err, c.want)
		}
	}
}

// A bind with missing create fails the attach on a missing source, as one with missing fail does: the launcher makes it
// before the launch, and the attach makes nothing
func TestAttachMissingCreate(t *testing.T) {
	missing(t, MissingCreate)
}

func TestAttachMissingFail(t *testing.T) {
	missing(t, MissingFail)
}

func missing(t *testing.T, value string) {
	t.Helper()
	d := t.TempDir()
	pid := held(t, t.TempDir())
	l := &List{Mounts: []Mount{{Type: TypeBind, RW: true, Source: d + "/missing", Dest: "/m", Missing: value}}}
	if err := into(t, pid, l); err == nil || !strings.Contains(err.Error(), unix.ENOENT.Error()) {
		t.Errorf("A missing source: %v", err)
	}
	if opts := mountOpts(t, pid)["/"]; !strings.Contains(opts, ",rw,") {
		t.Errorf("/ is mounted %s after a failed attach", opts)
	}
}
