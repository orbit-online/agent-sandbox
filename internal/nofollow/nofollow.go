// Package nofollow opens what a mount takes or goes onto, a launcher's bind source or mount point and a grant's
// source, by the one link rule (models/launch-attach.als L15, models/structure-mounts.als S11): every name before the
// last must be a directory, and a link there fails the open; the last name is taken as it is, a link as the link
package nofollow

import (
	"errors"
	"fmt"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"
)

// Make makes the missing name in dir, last when it is the last name of the path
type Make func(dir int, name string, last bool) error

// Open opens path, absolute and clean, from root, an fd of the directory that stands for /, a name at a time, and
// returns an O_PATH fd of what is at its last name. With mk, a missing name is made first
func Open(root int, path string, mk Make) (int, error) {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path {
		return -1, fmt.Errorf("%q isn't a clean absolute path", path)
	}
	cur, err := unix.Dup(root)
	if err != nil {
		return -1, err
	}
	names := strings.Split(strings.TrimPrefix(path, "/"), "/")
	if path == "/" {
		names = nil
	}
	how := unix.OpenHow{Flags: unix.O_PATH | unix.O_NOFOLLOW | unix.O_CLOEXEC,
		Resolve: unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_BENEATH}
	for i, name := range names {
		last := i == len(names)-1
		next, err := unix.Openat2(cur, name, &how)
		if errors.Is(err, unix.ENOENT) && mk != nil {
			if err = mk(cur, name, last); err == nil || errors.Is(err, unix.EEXIST) {
				next, err = unix.Openat2(cur, name, &how)
			}
		}
		unix.Close(cur)
		if err == nil {
			err = check(next, last)
			if err != nil {
				unix.Close(next)
			}
		}
		if at := "/" + strings.Join(names[:i+1], "/"); errors.Is(err, errLink) {
			return -1, fmt.Errorf("Opening %s: %s is %w", path, at, err)
		} else if err != nil {
			return -1, fmt.Errorf("Opening %s at %s: %w", path, at, err)
		}
		cur = next
	}
	return cur, nil
}

// check refuses a link before the last name, and a magic link anywhere: resolved in the sandbox, a link of procfs
// jumps to the object it stands for on the host, a process's root or fd, wherever it is mounted
func check(fd int, last bool) error {
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFLNK {
		return nil
	}
	if !last {
		return errLink
	}
	var fs unix.Statfs_t
	if err := unix.Fstatfs(fd, &fs); err != nil {
		return err
	}
	if fs.Type == unix.PROC_SUPER_MAGIC {
		return errMagic
	}
	return nil
}

var (
	errLink  = linkError("a link")
	errMagic = linkError("a link of procfs")
)

type linkError string

func (e linkError) Error() string { return string(e) }

func (e linkError) Is(target error) bool { return target == unix.ELOOP || target == errLink }

// OwnDir refuses what fd stands for unless it is a directory owned by uid, naming what it is instead. Another user
// can make a name first where every user writes, and that object is theirs whatever mode it has (L17)
func OwnDir(fd, uid int) error {
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return err
	}
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFDIR:
		if int(st.Uid) != uid {
			return fmt.Errorf("a directory of uid %d, not of uid %d", st.Uid, uid)
		}
		return nil
	case unix.S_IFLNK:
		return errors.New("a link, not a directory")
	case unix.S_IFREG:
		return errors.New("a regular file, not a directory")
	default:
		return fmt.Errorf("a file of type %#o, not a directory", st.Mode&unix.S_IFMT)
	}
}

// Root opens / of the calling thread
func Root() (int, error) {
	return unix.Open("/", unix.O_PATH|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
}
