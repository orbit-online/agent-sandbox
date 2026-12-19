package main

import (
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"syscall"
	"time"

	"github.com/docopt/docopt-go"
	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/journal"
)

const usage = `app-log - Pass the output of the app on and copy it into the journal of the sandbox

Usage:
  app-log [--no-journal] <identifier> <pid>
  app-log --help

Options:
  --no-journal  The sandbox has no journald: pass the output on alone.

app-run.sh starts it inside the sandbox with permissions.journal sandbox,
with the output of the app at <pid>, stdout and stderr in one, on stdin. It
writes what it reads to stdout, on to the launcher, and copies it to the
journald of the sandbox as <identifier>, on the stream socket
/run/systemd/journal/stdout, from when that socket exists. Up to 256 KiB wait
for the journal; what comes beyond is left out of the copy until the journal
has taken some, and a line there says how much.

It ends at the end of its input, or once the app has exited and what it left
in the pipe is read, so that processes of the app still holding the pipe keep
neither it nor app-run.sh, which waits for it.
`

const (
	socketPath = "/run/systemd/journal/stdout"
	// Reads what the app left in the pipe; long enough for a launcher that is slow to take the last of it
	drainTime = 200 * time.Millisecond
	flushTime = time.Second
)

func main() {
	journal.Setup()
	opts, _ := docopt.ParseDoc(usage)
	ident, _ := opts.String("<identifier>")
	pid, err := opts.Int("<pid>")
	if err == nil {
		j := newStream(socketPath, ident)
		if opts["--no-journal"] == true {
			j.stop()
		}
		err = run(0, os.Stdout, pid, j)
	}
	if err != nil {
		slog.Error("app-log", "err", err)
		os.Exit(1)
	}
}

func run(fd int, out io.Writer, pid int, j *stream) error {
	// The poller only takes a non-blocking fd, and a read deadline needs it
	if err := syscall.SetNonblock(fd, true); err != nil {
		return fmt.Errorf("Make the input non-blocking: %w", err)
	}
	in := os.NewFile(uintptr(fd), "input")
	go j.run()
	go func() {
		if waitExit(pid) {
			in.SetReadDeadline(time.Now().Add(drainTime))
		}
	}()
	_, err := io.Copy(io.MultiWriter(out, j), in)
	j.end(flushTime)
	if err != nil && !errors.Is(err, os.ErrDeadlineExceeded) {
		return fmt.Errorf("Pass the output on: %w", err)
	}
	return nil
}

// The app is no child of this process. Gone before the pidfd: reaped by app-run.sh already. Without a pidfd the
// input ends at its end alone, as a deadline would leave the app writing into a pipe nobody reads
func waitExit(pid int) bool {
	fd, err := unix.PidfdOpen(pid, 0)
	if err != nil {
		return err == unix.ESRCH
	}
	defer unix.Close(fd)
	for {
		_, err := unix.Poll([]unix.PollFd{{Fd: int32(fd), Events: unix.POLLIN}}, -1)
		if err != unix.EINTR {
			return err == nil
		}
	}
}
