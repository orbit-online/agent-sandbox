package hostsock

import (
	"fmt"
	"net"
	"os"
	"path/filepath"
	"time"

	"golang.org/x/sys/unix"
)

// Bound through /proc/self/fd/<fd>/, the file name of an address must fit the 108 bytes of a socket path
const MaxAddrName = 80

func UnsetVariable(path string) string {
	unset := ""
	os.Expand(path, func(v string) string {
		if _, ok := os.LookupEnv(v); !ok && unset == "" {
			unset = v
		}
		return ""
	})
	return unset
}

// Bound through the fd of the directory, so the address isn't held to the 108 bytes of a socket path. Hence not
// unlinked by that path on close: the fd is gone by then
func Listen(dir, rel string) (*net.UnixListener, error) {
	parent := filepath.Join(dir, filepath.Dir(rel))
	if err := os.MkdirAll(parent, 0o700); err != nil {
		return nil, err
	}
	dfd, err := unix.Open(parent, unix.O_PATH|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	defer unix.Close(dfd)
	name := filepath.Base(rel)
	_ = unix.Unlinkat(dfd, name, 0)
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: fmt.Sprintf("/proc/self/fd/%d/%s", dfd, name), Net: "unix"})
	if err != nil {
		return nil, err
	}
	ln.SetUnlinkOnClose(false)
	return ln, nil
}

// Through the fd of the directory, as Listen binds
func DialPath(path string, timeout time.Duration) (*net.UnixConn, error) {
	dfd, err := unix.Open(filepath.Dir(path), unix.O_PATH|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	defer unix.Close(dfd)
	conn, err := net.DialTimeout("unix", fmt.Sprintf("/proc/self/fd/%d/%s", dfd, filepath.Base(path)), timeout)
	if err != nil {
		return nil, err
	}
	return conn.(*net.UnixConn), nil
}
