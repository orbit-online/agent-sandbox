package main

import (
	"errors"
	"fmt"
	"net"
	"os"
	"strconv"

	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/proc"
)

func holdClient(args []string) int {
	pid, err := 0, error(nil)
	if len(args) != 1 {
		err = errors.New("Usage: sandbox-hold <pid>")
	} else if pid, err = strconv.Atoi(args[0]); err != nil {
		err = fmt.Errorf("Parse pid %q: %w", args[0], err)
	}
	if err == nil {
		err = request("hold\n", pid)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "sandbox-hold: %s\n", err)
		return 1
	}
	return 0
}

func peer(conn *net.UnixConn) (int, int, error) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return 0, -1, fmt.Errorf("Get client socket: %w", err)
	}
	var cred *unix.Ucred
	peerPidfd := -1
	var credErr error
	if err := raw.Control(func(fd uintptr) {
		if cred, credErr = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED); credErr == nil {
			peerPidfd, credErr = unix.GetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_PEERPIDFD)
		}
	}); err != nil || credErr != nil {
		return 0, -1, fmt.Errorf("Get client credentials: %w", errors.Join(err, credErr))
	}
	return int(cred.Uid), peerPidfd, nil
}

// hold answers the FHS env's bwrap, which holds its child until the answer (models/launch-attach.als): once per
// launch (L13, ServeOnce), whatever comes of it, and only for a child in M2 (OwnerCheck)
func (srv *server) hold(conn *net.UnixConn, targetPidfd int) error {
	if !srv.held.CompareAndSwap(false, true) {
		return errors.New("The hold was answered already")
	}
	uid, peerPidfd, err := peer(conn)
	if err != nil {
		return err
	}
	defer unix.Close(peerPidfd)
	sandbox, err := sandboxUserns(srv.bwrap, srv.bwrapPidfd)
	if err != nil {
		return err
	}
	defer unix.Close(sandbox)
	return authorizeHold(sandbox, peerPidfd, uid, targetPidfd)
}

// sandboxUserns opens U1, the user namespace of bwrap's child: the init of the sandbox's pid namespace, beside the
// launcher's helper, which may not have been reaped yet
func sandboxUserns(bwrap, bwrapPidfd int) (int, error) {
	data, err := proc.Children(bwrap)
	if err != nil {
		return -1, fmt.Errorf("Read bwrap's children: %w", err)
	}
	child := 0
	for _, f := range data {
		pid, err := strconv.Atoi(f)
		if err != nil {
			return -1, fmt.Errorf("Parse bwrap's child %q: %w", f, err)
		}
		if _, nsInit, err := proc.Parent(pid); err == nil && nsInit {
			if child != 0 {
				return -1, errors.New("bwrap has two children that are a pid namespace's init")
			}
			child = pid
		}
	}
	if child == 0 {
		return -1, errors.New("bwrap has no child that is a pid namespace's init")
	}
	fd, err := unix.Open(fmt.Sprintf("/proc/%d/ns/user", child), unix.O_RDONLY|unix.O_CLOEXEC, 0)
	if err != nil {
		return -1, fmt.Errorf("Open the user namespace of bwrap's child: %w", err)
	}
	// The child's pid named bwrap's child while bwrap lives: as its init, the child ends bwrap when it exits
	if ppid, _, err := proc.Parent(child); err != nil || ppid != bwrap || !proc.Alive(bwrapPidfd) {
		unix.Close(fd)
		return -1, errors.New("bwrap's child exited")
	}
	return fd, nil
}

// authorizeHold checks that the client is in the sandbox's user namespace U1 and that the target's mount namespace is
// owned by a user namespace whose parent is U1: M2, as the app holds no capability in U2 to make another one (L4).
// Whether the target still waits on its block fd isn't checked: an app process can block reading the same fd number
func authorizeHold(sandbox, clientPidfd, uid, targetPidfd int) error {
	clientNs, _, err := openUserns(clientPidfd, uid)
	if err != nil {
		return fmt.Errorf("Client: %w", err)
	}
	defer unix.Close(clientNs)
	if !sameFd(clientNs, sandbox) {
		return errors.New("Client isn't in the sandbox's user namespace")
	}
	mnt, pid, err := openNs(targetPidfd, uid, "mnt")
	if err != nil {
		return fmt.Errorf("Target: %w", err)
	}
	defer unix.Close(mnt)
	owner, err := unix.IoctlRetInt(mnt, unix.NS_GET_USERNS)
	if err != nil {
		return fmt.Errorf("Get the owner of process %d's mount namespace: %w", pid, err)
	}
	defer unix.Close(owner)
	parent, err := unix.IoctlRetInt(owner, unix.NS_GET_PARENT)
	if err != nil {
		return fmt.Errorf("Process %d's mount namespace isn't the sandbox's: %w", pid, err)
	}
	defer unix.Close(parent)
	if !sameFd(parent, sandbox) {
		return fmt.Errorf("Process %d's mount namespace isn't owned by a user namespace of the sandbox's", pid)
	}
	return nil
}

func sameFd(a, b int) bool {
	same, err := sameNs(a, "/proc/self/fd/"+strconv.Itoa(b))
	return err == nil && same
}
