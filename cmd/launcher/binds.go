package main

import (
	"errors"
	"fmt"
	"io/fs"
	"os"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/attach"
	"github.com/orbit-online/agent-sandbox/internal/nofollow"
)

// bindSource is the source of an enabled bind of the launcher, bwrap's or the mount list's, and what a missing one
// does, as attach.Mount's Missing
type bindSource struct {
	Src     string `json:"src"`
	Missing string `json:"missing"`
}

// prepareBinds fails the start on a missing source the launch needs, and makes the ones it creates. The attach fails
// on these too, but only at the hold, after the app unit has started
func prepareBinds(binds []bindSource) error {
	for _, b := range binds {
		switch b.Missing {
		case attach.MissingFail:
			if _, err := os.Lstat(b.Src); errors.Is(err, fs.ErrNotExist) {
				return fmt.Errorf("Bind source %s is missing", b.Src)
			} else if err != nil {
				return fmt.Errorf("Bind source %s: %w", b.Src, err)
			}
		case attach.MissingSkip:
		case attach.MissingCreate:
			if err := makeSource(b.Src); err != nil {
				return fmt.Errorf("Making the bind source: %w", err)
			}
		default:
			return fmt.Errorf("Bind source %s: missing is %q", b.Src, b.Missing)
		}
	}
	return nil
}

// makeSource makes every missing name of src a private directory. It follows no link, as the attach doesn't: one
// before the last name would have it make folders where the link points, and the attach refuse the source
func makeSource(src string) error {
	root, err := nofollow.Root()
	if err != nil {
		return err
	}
	defer unix.Close(root)
	fd, err := nofollow.Open(root, src, func(dir int, name string, _ bool) error {
		if err := unix.Mkdirat(dir, name, 0o700); err != nil {
			return err
		}
		made, err := unix.Openat2(dir, name, &unix.OpenHow{Flags: unix.O_RDONLY | unix.O_DIRECTORY | unix.O_NOFOLLOW |
			unix.O_CLOEXEC, Resolve: unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_BENEATH})
		if err != nil {
			return err
		}
		defer unix.Close(made)
		// The umask may have taken bits off
		return unix.Fchmod(made, 0o700)
	})
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	if err := nofollow.OwnDir(fd, os.Getuid()); err != nil {
		return fmt.Errorf("%s is %w", src, err)
	}
	return nil
}
