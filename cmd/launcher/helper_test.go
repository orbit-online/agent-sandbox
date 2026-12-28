package main

import (
	"bytes"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

func TestOpenNsGone(t *testing.T) {
	self, err := unix.PidfdOpen(os.Getpid(), 0)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(self)
	ns, err := openNs(os.Getpid(), self)
	if err != nil {
		t.Fatal(err)
	}
	closeNs(ns)
	cmd := exec.Command("true")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	gone, err := unix.PidfdOpen(cmd.Process.Pid, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(gone)
	cmd.Wait()
	if ns, err := openNs(os.Getpid(), gone); err == nil {
		closeNs(ns)
		t.Error("Opened the namespaces of another process than the one of the pidfd")
	}
}

func TestNetnsEnvironment(t *testing.T) {
	w := newWorld(t)
	seen := filepath.Join(w.dir, "env")
	nsenter := w.script("nsenter", "export -p >>"+seen)
	t.Setenv("PATH", "/sandbox/writes/bin:"+os.Getenv("PATH"))
	t.Setenv("OF_THE_SANDBOX", "1")
	if err := runIn(nsenter, "/hook", nil, io.Discard); err != nil {
		t.Fatal(err)
	}
	if err := ipIn(nsenter, "/ip", nil).Run(); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"/hook\n", "/ip -batch -\n"} {
		if !strings.Contains(w.calls(), want) {
			t.Errorf("calls %q lack %q", w.calls(), want)
		}
	}
	env, err := os.ReadFile(seen)
	if err != nil {
		t.Fatal(err)
	}
	for _, leaked := range []string{"/sandbox/writes/bin", "OF_THE_SANDBOX"} {
		if strings.Contains(string(env), leaked) {
			t.Errorf("%s reached what runs in the netns: %s", leaked, env)
		}
	}
}

func TestConnectMarkers(t *testing.T) {
	for _, c := range []struct {
		name string
		spec helperSpec
		want []string
	}{
		{"on the host without a network", helperSpec{Units: &hostUnits{}}, []string{stepSandbox, stepNetwork}},
		{"in the FHS env", helperSpec{}, nil},
	} {
		t.Run(c.name, func(t *testing.T) {
			var buf bytes.Buffer
			prev := slog.Default()
			slog.SetDefault(slog.New(slog.NewTextHandler(&buf, nil)))
			defer slog.SetDefault(prev)
			if warnings, err := connect(c.spec, os.Getpid()); err != nil || len(warnings) > 0 {
				t.Fatalf("connect: %v, %v", warnings, err)
			}
			var got []string
			for _, line := range strings.Split(buf.String(), "\n") {
				if _, step, ok := strings.Cut(line, "msg=Step step="); ok {
					got = append(got, step)
				}
			}
			if strings.Join(got, " ") != strings.Join(c.want, " ") {
				t.Errorf("markers %q, want %q", got, c.want)
			}
		})
	}
}

func TestConnectHooksWithoutNetwork(t *testing.T) {
	w := newWorld(t)
	spec := helperSpec{NetHooks: &netHooks{Nsenter: w.script("nsenter", ""), Hooks: []string{"/first", "/second"}}}
	if warnings, err := connect(spec, os.Getpid()); err != nil || len(warnings) > 0 {
		t.Fatalf("connect: %v, %v", warnings, err)
	}
	first, second := strings.Index(w.calls(), "/first\n"), strings.Index(w.calls(), "/second\n")
	if first < 0 || second < first {
		t.Errorf("calls %q", w.calls())
	}
}
