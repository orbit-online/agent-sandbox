// Package caller checks who runs a privileged helper of the sandbox (netns-netkit, sandbox-hooks) and what it names:
// the caller a human, a sandbox name, a network namespace of the caller's below its own user namespace
package caller

import (
	"errors"
	"fmt"
	"os"
	"os/user"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"

	"golang.org/x/sys/unix"
)

// The module caps names at 47 characters too
var SandboxName = regexp.MustCompile(`^[a-z][a-z0-9-]{0,46}$`)

const SandboxNameRule = "[a-z][a-z0-9-]*, at most 47 characters"

// Human refuses callers outside group users: the setgid wrappers take the group of the file, so the group can't limit
// who runs them. Whoever runs netns-netkit gives their own namespaces a network outside the host firewall
func Human() error {
	g, err := user.LookupGroup("users")
	if err != nil {
		return fmt.Errorf("Looking up group users: %w", err)
	}
	gid, _ := strconv.Atoi(g.Gid)
	groups, err := unix.Getgroups()
	if err != nil {
		return fmt.Errorf("Reading the groups of the caller: %w", err)
	}
	if unix.Getgid() != gid && !slices.Contains(groups, gid) {
		return errors.New("Only members of group users may run " + filepath.Base(os.Args[0]))
	}
	return nil
}
