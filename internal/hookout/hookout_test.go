package hookout

import (
	"errors"
	"fmt"
	"strings"
	"testing"
)

// The output passes on whole; the report keeps the last lines, a line cut by the byte limit left out
func TestTail(t *testing.T) {
	var journal strings.Builder
	tail := NewTail(&journal)
	for i := range 30 {
		fmt.Fprintf(tail, "line %d\n", i)
	}
	tail.Write([]byte("\n\n"))
	if !strings.HasPrefix(journal.String(), "line 0\nline 1\n") || strings.Count(journal.String(), "\n") != 32 {
		t.Errorf("Passed on %q", journal.String())
	}
	got := tail.Lines()
	if lines := strings.Split(got, "\n"); len(lines) != MaxLines || lines[0] != "line 10" || lines[19] != "line 29" {
		t.Errorf("Lines %q", got)
	}

	long := NewTail(&journal)
	long.Write([]byte("first " + strings.Repeat("x", MaxBytes) + "\nlast\n"))
	if got := long.Lines(); got != "last" {
		t.Errorf("Cut lines %q", got)
	}
	if got := NewTail(&journal).Lines(); got != "" {
		t.Errorf("No output: %q", got)
	}
}

func TestReport(t *testing.T) {
	for path, want := range map[string]string{
		"/nix/store/0123456789abcdfghijklmnpqrsvwxyz-mesh-up":          "mesh-up",
		"/nix/store/0123456789abcdfghijklmnpqrsvwxyz-mesh/bin/mesh-up": "mesh-up",
		"/etc/hooks/route": "route",
		// Not a hash: e is no letter of Nix's base32
		"/nix/store/e123456789abcdfghijklmnpqrsvwxyz-x": "e123456789abcdfghijklmnpqrsvwxyz-x",
	} {
		if got := Name(path); got != want {
			t.Errorf("Name(%q) = %q, want %q", path, got, want)
		}
	}
	var journal strings.Builder
	tail := NewTail(&journal)
	tail.Write([]byte("RTNETLINK answers: File exists\n"))
	if got := Report("/etc/hooks/route", errors.New("exit status 2"), tail); got != "route: exit status 2\nRTNETLINK answers: File exists" {
		t.Errorf("Report %q", got)
	}
	if got := Report("/etc/hooks/route", errors.New("exit status 2"), NewTail(&journal)); got != "route: exit status 2" {
		t.Errorf("Report without output %q", got)
	}
}
