package attach

import (
	"fmt"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/nofollow"
)

// walk opens dest in M2 from its root (NoLinkDest, L15). With create, it makes what is missing: directories, and the
// last name as a file unless dir
func walk(root int, dest string, create, dir bool) (int, error) {
	var mk nofollow.Make
	if create {
		mk = func(at int, name string, last bool) error {
			if !last || dir {
				return unix.Mkdirat(at, name, 0o755)
			}
			f, err := unix.Openat2(at, name, &unix.OpenHow{Flags: unix.O_CREAT | unix.O_EXCL | unix.O_WRONLY |
				unix.O_CLOEXEC, Mode: 0o644, Resolve: unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_BENEATH})
			if err == nil {
				unix.Close(f)
			}
			return err
		}
	}
	fd, err := nofollow.Open(root, dest, mk)
	if err != nil {
		return -1, fmt.Errorf("The mount point: %w", err)
	}
	return fd, nil
}
