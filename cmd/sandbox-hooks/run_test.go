package main

import (
	"errors"
	"io"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/docopt/docopt-go"
	"github.com/orbit-online/agent-sandbox/internal/caller"
	"github.com/orbit-online/agent-sandbox/internal/hookout"
)

// captured runs f with what it writes to stdout in stdout and to stderr in stderr
func captured(t *testing.T, stdout, stderr *string, f func() error) error {
	t.Helper()
	outR, outW, _ := os.Pipe()
	errR, errW, _ := os.Pipe()
	saved := [2]*os.File{os.Stdout, os.Stderr}
	os.Stdout, os.Stderr = outW, errW
	done := make(chan [2]string)
	go func() {
		o, _ := io.ReadAll(outR)
		e, _ := io.ReadAll(errR)
		done <- [2]string{string(o), string(e)}
	}()
	err := f()
	os.Stdout, os.Stderr = saved[0], saved[1]
	outW.Close()
	errW.Close()
	got := <-done
	*stdout, *stderr = got[0], got[1]
	return err
}

// Absolute paths of the tools the hooks use: they get no PATH
func tools(t *testing.T, names ...string) map[string]string {
	t.Helper()
	tool := map[string]string{}
	for _, name := range names {
		p, err := exec.LookPath(name)
		if err != nil {
			t.Fatal(err)
		}
		tool[name] = p
	}
	return tool
}

// short runs f with *limit lowered to d. Only the calls that wait for a limit get one this short: on a busy builder it
// cuts off any hook
func short(limit *time.Duration, d time.Duration, f func()) {
	saved := *limit
	*limit = d
	defer func() { *limit = saved }()
	f()
}

// A hook gets its arguments, the files on fd 3 on, an empty environment, / and stdin from /dev/null, its stdout on
// stderr; every hook runs, and one failing or running past the timeout makes errHooks
func TestRunHooks(t *testing.T) {
	t.Setenv("LEAK", "1")
	dir := t.TempDir()
	out := dir + "/out"
	tool := tools(t, "env", "grep", "tr", "readlink", "sleep")
	write(t, dir+"/ok", `#!/bin/sh
{ echo "args=$*"; echo "env=$(`+tool["env"]+` | `+tool["grep"]+` -v '^PWD=\|^SHLVL=\|^_=' | `+tool["tr"]+` '\n' ' ')"
  echo "pwd=$(pwd)"; echo "fd3=$(`+tool["readlink"]+` /proc/self/fd/3)"; read -r line; echo "stdin=$?"; } > `+out+`
echo to-stdout
`, 0o755)
	write(t, dir+"/fail", "#!/bin/sh\necho 'RTNETLINK answers: File exists' >&2\nexit 1\n", 0o755)
	write(t, dir+"/refuse", "#!/bin/sh\nexit 2\n", 0o755)
	// Leaves a process holding its output, which doesn't hold it up or make it fail
	write(t, dir+"/daemon", "#!/bin/sh\n"+tool["sleep"]+" 30 &\n", 0o755)
	write(t, dir+"/slow", "#!/bin/sh\n"+tool["sleep"]+" 30\n", 0o755)
	netns, err := os.Open("/proc/self/ns/net")
	if err != nil {
		t.Fatal(err)
	}
	defer netns.Close()
	want, _ := os.Readlink("/proc/self/ns/net")
	r, w, _ := os.Pipe()
	stderr := os.Stderr
	os.Stderr = w
	err = runHooks([]hook{{Path: dir + "/ok"}}, "start", 1000, "work", []*os.File{netns})
	os.Stderr = stderr
	w.Close()
	buf := make([]byte, 64)
	n, _ := r.Read(buf)
	if err != nil {
		t.Fatalf("runHooks: %v", err)
	}
	if !strings.Contains(string(buf[:n]), "to-stdout") {
		t.Errorf("stdout of the hook not on stderr: %q", buf[:n])
	}
	got, _ := os.ReadFile(out)
	for _, line := range []string{"args=start 1000 work\n", "env=\n", "pwd=/\n", "fd3=" + want, "stdin=1"} {
		if !strings.Contains(string(got), line) {
			t.Errorf("hook saw %q, want %q", got, line)
		}
	}
	os.Remove(out)
	began := time.Now()
	short(&hookOutputDelay, 200*time.Millisecond, func() {
		err = runHook(hook{Path: dir + "/daemon"}, "stop", 1000, "", nil, hookout.NewTail(io.Discard))
	})
	if err != nil || time.Since(began) > 10*time.Second {
		t.Errorf("hook leaving a process: err = %v after %s", err, time.Since(began))
	}
	var report, journal string
	began = time.Now()
	short(&hookTimeout, time.Second, func() {
		err = captured(t, &report, &journal, func() error {
			return runHooks([]hook{{Path: dir + "/slow"}}, "stop", 1000, "", nil)
		})
	})
	if !errors.Is(err, errHooks) || report != "slow: Killed after 1s\n" {
		t.Errorf("slow hook: err = %v, report %q, want killed", err, report)
	}
	if d := time.Since(began); d > 10*time.Second {
		t.Errorf("slow hook ran %s, past its timeout", d)
	}
	err = captured(t, &report, &journal, func() error {
		return runHooks([]hook{{Path: dir + "/fail"}, {Path: dir + "/refuse"}, {Path: dir + "/ok"}}, "stop", 1000, "", nil)
	})
	// The failed hooks on stdout, named, why and the last of their output; their output whole on stderr
	if want := "fail: exit status 1\nRTNETLINK answers: File exists\n\nrefuse: exit status 2\n"; report != want {
		t.Errorf("report %q, want %q", report, want)
	}
	if !strings.Contains(journal, "RTNETLINK answers: File exists") {
		t.Errorf("output of the hook not on stderr: %q", journal)
	}
	if !errors.Is(err, errHooks) {
		t.Errorf("failing hooks: err = %v, want errHooks", err)
	}
	if got, _ := os.ReadFile(out); !strings.Contains(string(got), "args=stop 1000 \n") {
		t.Errorf("hook after the failing ones didn't run: %q", got)
	}
	// A capability the process doesn't hold: the hook doesn't run
	err = captured(t, &report, &journal, func() error {
		return runHooks([]hook{{Path: dir + "/ok", caps: []uintptr{capNames["CAP_SYS_ADMIN"]}}}, "stop", 1000, "", nil)
	})
	if !errors.Is(err, errHooks) || !strings.HasPrefix(report, "ok: The wrapper doesn't hold capability") {
		t.Errorf("hook with a capability not held: err = %v, report %q", err, report)
	}
}

// run checks what the caller names before any hook runs, and runs only the hooks of the phase
func TestRun(t *testing.T) {
	dir := t.TempDir()
	me := uint32(os.Getuid())
	t.Cleanup(func() { human = caller.Human })
	human = func() error { return errors.New("Only members of group users") }
	write(t, dir+"/hooks.json", "{}", 0o644)
	if err := run(docopt.Opts{"--name": "claude-desktop", "start": false}, dir+"/hooks.json", me); err == nil {
		t.Error("a caller outside group users ran")
	}
	human = func() error { return nil }
	tool := tools(t, "touch")
	write(t, dir+"/hook", "#!/bin/sh\n"+tool["touch"]+" "+dir+"/ran-$1\n", 0o755)
	write(t, dir+"/hooks.json", `{"start": [{"path": "`+dir+`/hook"}], "stop": [{"path": "`+dir+`/hook"}]}`, 0o644)
	parse := func(args ...string) docopt.Opts {
		opts, err := docopt.ParseArgs(usage, args, "")
		if err != nil {
			t.Fatal(err)
		}
		return opts
	}
	for _, tc := range []struct {
		args []string
		want string
	}{
		{[]string{"stop", "--name=Work"}, "is not [a-z]"},
		{[]string{"stop", "--name="}, "is not [a-z]"},
		{[]string{"start", "--name=claude-desktop", "0"}, "is not a process"},
		{[]string{"start", "--name=claude-desktop", "x"}, "is not a process"},
		{[]string{"start", "--name=claude-desktop", strconv.Itoa(os.Getpid())}, "shares the caller's network namespace"},
	} {
		if err := run(parse(tc.args...), dir+"/hooks.json", me); err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%v: err = %v, want %q", tc.args, err, tc.want)
		}
	}
	if _, err := os.Stat(dir + "/ran-start"); err == nil {
		t.Error("a start hook ran though the checks refused")
	}
	if err := run(parse("stop", "--name=work"), dir+"/hooks.json", me); err != nil {
		t.Fatalf("stop: %v", err)
	}
	if _, err := os.Stat(dir + "/ran-stop"); err != nil {
		t.Error("the stop hook didn't run")
	}
	if _, err := os.Stat(dir + "/ran-start"); err == nil {
		t.Error("a start hook ran for stop")
	}
}
