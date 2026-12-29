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
		err = fmt.Errorf("Parsing pid %q: %w", args[0], err)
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
		return 0, -1, fmt.Errorf("Getting client socket: %w", err)
	}
	var cred *unix.Ucred
	peerPidfd := -1
	var credErr error
	if err := raw.Control(func(fd uintptr) {
		if cred, credErr = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED); credErr == nil {
			peerPidfd, credErr = unix.GetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_PEERPIDFD)
		}
	}); err != nil || credErr != nil {
		return 0, -1, fmt.Errorf("Getting client credentials: %w", errors.Join(err, credErr))
	}
	return int(cred.Uid), peerPidfd, nil
}

// hold answers the FHS env's bwrap, which holds its child until the answer (models/launch-attach.als): once per
// launch (L13, ServeOnce), whatever comes of it, only for a child in M2 (OwnerCheck), and ok only once the launcher's
// mounts are attached there and its root is read-only (L12)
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
	ns, err := authorizeHold(sandbox, peerPidfd, uid, targetPidfd)
	if err != nil {
		return err
	}
	defer ns.close()
	return srv.mounts.Into(ns.user, ns.mnt, ns.uts, ns.net)
}

// sandboxUserns opens U1, the user namespace of bwrap's child: the init of the sandbox's pid namespace, beside the
// launcher's helper, which may not have been reaped yet
func sandboxUserns(bwrap, bwrapPidfd int) (int, error) {
	data, err := proc.Children(bwrap)
	if err != nil {
		return -1, fmt.Errorf("Reading bwrap's children: %w", err)
	}
	child := 0
	for _, f := range data {
		pid, err := strconv.Atoi(f)
		if err != nil {
			return -1, fmt.Errorf("Parsing bwrap's child %q: %w", f, err)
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
		return -1, fmt.Errorf("Opening the user namespace of bwrap's child: %w", err)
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
func authorizeHold(sandbox, clientPidfd, uid, targetPidfd int) (*heldNs, error) {
	clientNs, _, err := openUserns(clientPidfd, uid)
	if err != nil {
		return nil, fmt.Errorf("Client: %w", err)
	}
	defer unix.Close(clientNs)
	if !sameFd(clientNs, sandbox) {
		return nil, errors.New("Client isn't in the sandbox's user namespace")
	}
	ns := &heldNs{}
	mnt, pid, err := openNs(targetPidfd, uid, "mnt")
	if err != nil {
		return nil, fmt.Errorf("Target: %w", err)
	}
	ns.mnt = os.NewFile(uintptr(mnt), "mnt")
	owner, err := unix.IoctlRetInt(mnt, unix.NS_GET_USERNS)
	if err != nil {
		ns.close()
		return nil, fmt.Errorf("Getting the owner of process %d's mount namespace: %w", pid, err)
	}
	defer unix.Close(owner)
	parent, err := unix.IoctlRetInt(owner, unix.NS_GET_PARENT)
	if err != nil {
		ns.close()
		return nil, fmt.Errorf("Process %d's mount namespace isn't the sandbox's: %w", pid, err)
	}
	ns.user = os.NewFile(uintptr(parent), "user")
	if !sameFd(parent, sandbox) {
		ns.close()
		return nil, fmt.Errorf("Process %d's mount namespace isn't owned by a user namespace of the sandbox's", pid)
	}
	uts, _, err := openNs(targetPidfd, uid, "uts")
	if err != nil {
		ns.close()
		return nil, fmt.Errorf("Target: %w", err)
	}
	ns.uts = os.NewFile(uintptr(uts), "uts")
	net, _, err := openNs(targetPidfd, uid, "net")
	if err != nil {
		ns.close()
		return nil, fmt.Errorf("Target: %w", err)
	}
	ns.net = os.NewFile(uintptr(net), "net")
	return ns, nil
}

// What the attach takes of the held child: its mount namespace M2, the user namespace U1 above the one owning M2, and
// its uts and network namespaces
type heldNs struct{ mnt, user, uts, net *os.File }

func (n *heldNs) close() {
	for _, f := range []*os.File{n.mnt, n.user, n.uts, n.net} {
		if f != nil {
			f.Close()
		}
	}
}

func sameFd(a, b int) bool {
	same, err := sameNs(a, "/proc/self/fd/"+strconv.Itoa(b))
	return err == nil && same
}
