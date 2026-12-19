package main

import (
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"

	"github.com/docopt/docopt-go"
	"golang.org/x/sys/unix"

	"github.com/orbit-online/agent-sandbox/internal/attach"
	"github.com/orbit-online/agent-sandbox/internal/journal"
	"github.com/orbit-online/agent-sandbox/internal/proc"
)

const usage = `subid-broker - Write uid and gid maps for user namespaces inside a sandbox

Usage:
  subid-broker [--cgroup-ro] <socket> <pid> <mounts> <cgroup>

Listens on <socket> for map requests from inside the sandbox, which reaches it
at /run/subid-broker.sock. The client and the target process must belong to
the client's uid, the client must be in a user namespace other than the
broker's, and the target's user namespace must be below the client's. The
broker writes the map from the target's parent user namespace, where the kernel
checks that the outer ids are mapped. Exits when the process <pid> (bwrap's)
does, or right away if it's gone already.

Called as newuidmap or newgidmap, it takes shadow's arguments
(<pid> <inner> <outer> <count>...) and sends the request to
$SUBID_BROKER_SOCKET, by default /run/subid-broker.sock.

Called as sandbox-hold <pid>, it asks for the process <pid>, the FHS env's
bwrap child held on its block fd, to be let go. The broker answers that once
per launch, and only for a process whose mount namespace is owned by a user
namespace whose parent is the sandbox's, the one of bwrap's child. It answers
ok once it has attached the mount list <mounts> (JSON, internal/attach) in
that namespace, with a bind of the cgroup directory <cgroup> at
/sys/fs/cgroup (read-only with --cgroup-ro), and remounted its root
read-only.
`

const defaultSocket = "/run/subid-broker.sock"

// From PATH, which the package's wrapper starts with util-linux
const nsenter = "nsenter"

func main() {
	journal.Setup()
	switch filepath.Base(os.Args[0]) {
	case "newuidmap":
		os.Exit(client("uid", os.Args[1:]))
	case "newgidmap":
		os.Exit(client("gid", os.Args[1:]))
	case "sandbox-hold":
		os.Exit(holdClient(os.Args[1:]))
	}
	// The broker's helper, run through nsenter in the target's parent user namespace
	if len(os.Args) == 3 && os.Args[1] == "write-map" {
		if err := writeMap(os.Args[2]); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	}
	// The attach helper, run through nsenter in the user namespace above the one owning the held child's mount namespace
	if len(os.Args) == 2 && os.Args[1] == "attach" {
		if err := attach.Helper(os.Stdin); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	}
	opts, err := docopt.ParseDoc(usage)
	if err != nil {
		slog.Error("Parse arguments", "err", err)
		os.Exit(2)
	}
	socket, _ := opts.String("<socket>")
	pid, err := opts.Int("<pid>")
	if err != nil {
		slog.Error("Parse <pid>", "err", err)
		os.Exit(2)
	}
	path, _ := opts.String("<mounts>")
	cgroup, _ := opts.String("<cgroup>")
	cgroupRO, _ := opts.Bool("--cgroup-ro")
	mounts, err := attach.Load(path, attach.Mount{Type: attach.TypeBind, RW: !cgroupRO, Source: cgroup,
		Dest: "/sys/fs/cgroup"})
	if err != nil {
		slog.Error(err.Error())
		os.Exit(1)
	}
	if err := serve(socket, pid, mounts); err != nil {
		slog.Error(err.Error())
		os.Exit(1)
	}
}

func parseMap(args []string) (int, string, error) {
	if len(args) < 4 || (len(args)-1)%3 != 0 {
		return 0, "", fmt.Errorf("Usage: <pid> <inner> <outer> <count> [<inner> <outer> <count>]...")
	}
	pid, err := strconv.Atoi(args[0])
	if err != nil {
		return 0, "", fmt.Errorf("Parse pid %q: %w", args[0], err)
	}
	var lines []string
	for i := 1; i < len(args); i += 3 {
		var ids [3]uint32
		for j := range ids {
			n, err := strconv.ParseUint(args[i+j], 10, 32)
			if err != nil {
				return 0, "", fmt.Errorf("Parse id %q: %w", args[i+j], err)
			}
			ids[j] = uint32(n)
		}
		lines = append(lines, fmt.Sprintf("%d %d %d", ids[0], ids[1], ids[2]))
	}
	return pid, strings.Join(lines, "\n") + "\n", nil
}

func client(kind string, args []string) int {
	pid, idMap, err := parseMap(args)
	if err == nil {
		err = request(kind+"\n"+idMap, pid)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "new%smap: %s\n", kind, err)
		return 1
	}
	return 0
}

// request sends body with a pidfd of pid to the broker and waits for its answer
func request(body string, pid int) error {
	pidfd, err := unix.PidfdOpen(pid, 0)
	if err != nil {
		return fmt.Errorf("Open pidfd for %d: %w", pid, err)
	}
	defer unix.Close(pidfd)
	socket := os.Getenv("SUBID_BROKER_SOCKET")
	if socket == "" {
		socket = defaultSocket
	}
	conn, err := net.DialUnix("unixpacket", nil, &net.UnixAddr{Name: socket, Net: "unixpacket"})
	if err != nil {
		return fmt.Errorf("Connect to the broker: %w", err)
	}
	defer conn.Close()
	if _, _, err := conn.WriteMsgUnix([]byte(body), unix.UnixRights(pidfd), nil); err != nil {
		return fmt.Errorf("Send request: %w", err)
	}
	reply := make([]byte, 4096)
	n, err := conn.Read(reply)
	if err != nil {
		return fmt.Errorf("Read reply: %w", err)
	}
	if r := string(reply[:n]); r != "ok" {
		return errors.New(r)
	}
	return nil
}

func serve(socket string, pid int, mounts *attach.List) error {
	// Opened before the socket exists: the launcher waits for it, so pid is still bwrap's
	pidfd, err := unix.PidfdOpen(pid, 0)
	if err != nil {
		return fmt.Errorf("Open pidfd for %d: %w", pid, err)
	}
	unix.Umask(0o077)
	l, err := net.ListenUnix("unixpacket", &net.UnixAddr{Name: socket, Net: "unixpacket"})
	if err != nil {
		return fmt.Errorf("Listen on %s: %w", socket, err)
	}
	// Close unlinks the socket
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, unix.SIGTERM, unix.SIGINT)
	go func() {
		<-sig
		l.Close()
	}()
	go func() {
		waitExit(pidfd)
		l.Close()
	}()
	srv := &server{bwrap: pid, bwrapPidfd: pidfd, mounts: mounts}
	for {
		conn, err := l.AcceptUnix()
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return nil
			}
			return fmt.Errorf("Accept: %w", err)
		}
		go func() {
			defer conn.Close()
			reply := "ok"
			if err := srv.handle(conn); err != nil {
				slog.Warn("Refused", "err", err)
				reply = err.Error()
			}
			_, _ = conn.Write([]byte(reply))
		}()
	}
}

// A pidfd turns readable once its process has exited
func waitExit(pidfd int) {
	fds := []unix.PollFd{{Fd: int32(pidfd), Events: unix.POLLIN}}
	for {
		if _, err := unix.Poll(fds, -1); err != unix.EINTR {
			return
		}
	}
}

// What a request is answered with besides itself: bwrap's process, whether the hold was asked for already, and the
// launcher's mounts
type server struct {
	bwrap, bwrapPidfd int
	held              atomic.Bool
	mounts            *attach.List
}

func (srv *server) handle(conn *net.UnixConn) error {
	buf := make([]byte, 16384)
	oob := make([]byte, unix.CmsgSpace(4))
	n, oobn, _, _, err := conn.ReadMsgUnix(buf, oob)
	if err != nil {
		return fmt.Errorf("Read request: %w", err)
	}
	var fds []int
	if msgs, err := unix.ParseSocketControlMessage(oob[:oobn]); err == nil && len(msgs) == 1 {
		fds, _ = unix.ParseUnixRights(&msgs[0])
	}
	if len(fds) != 1 {
		for _, fd := range fds {
			unix.Close(fd)
		}
		return fmt.Errorf("Request carries no pidfd")
	}
	targetPidfd := fds[0]
	defer unix.Close(targetPidfd)
	kind, idMap, _ := strings.Cut(string(buf[:n]), "\n")
	if kind == "hold" {
		return srv.hold(conn, targetPidfd)
	}
	if kind != "uid" && kind != "gid" {
		return fmt.Errorf("Unknown map kind %q", kind)
	}
	// Re-parsed so only well-formed lines reach the kernel
	if _, idMap, err = parseMap(append([]string{"0"}, strings.Fields(idMap)...)); err != nil {
		return err
	}

	uid, peerPidfd, err := peer(conn)
	if err != nil {
		return err
	}
	defer unix.Close(peerPidfd)

	parent, dir, pid, err := authorize(peerPidfd, uid, targetPidfd)
	if err != nil {
		return err
	}
	defer parent.Close()
	defer dir.Close()
	self, err := os.Executable()
	if err != nil {
		return fmt.Errorf("Find own executable: %w", err)
	}
	// The Go runtime is multithreaded and can't setns into a user namespace; nsenter can. Without
	// --preserve-credentials it becomes uid 0 there, which keeps the capabilities setns granted through the exec
	cmd := exec.Command(nsenter, "--user=/proc/self/fd/3", "--", self, "write-map", kind)
	cmd.ExtraFiles = []*os.File{parent, dir}
	cmd.Stdin = strings.NewReader(idMap)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("Write %s map of %d: %s", kind, pid, strings.TrimSpace(string(out)))
	}
	return nil
}

// Returns the parent user namespace of the target, its /proc directory and its pid
func authorize(clientPidfd, uid, targetPidfd int) (*os.File, *os.File, int, error) {
	clientNs, _, err := openUserns(clientPidfd, uid)
	if err != nil {
		return nil, nil, 0, fmt.Errorf("Client: %w", err)
	}
	defer unix.Close(clientNs)
	if same, err := sameNs(clientNs, "/proc/self/ns/user"); err != nil || same {
		return nil, nil, 0, fmt.Errorf("Client isn't in a sandbox")
	}
	targetNs, pid, err := openUserns(targetPidfd, uid)
	if err != nil {
		return nil, nil, 0, fmt.Errorf("Target: %w", err)
	}
	defer unix.Close(targetNs)
	dir, err := unix.Open("/proc/"+strconv.Itoa(pid), unix.O_PATH|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, nil, 0, fmt.Errorf("Open process %d: %w", pid, err)
	}
	dirF := os.NewFile(uintptr(dir), "proc")
	// As in openUserns: the directory is this process's only while its pidfd is alive
	if err := unix.PidfdSendSignal(targetPidfd, 0, nil, 0); err != nil {
		dirF.Close()
		return nil, nil, 0, fmt.Errorf("Process %d exited: %w", pid, err)
	}
	parent, err := unix.IoctlRetInt(targetNs, unix.NS_GET_PARENT)
	if err != nil {
		dirF.Close()
		return nil, nil, 0, fmt.Errorf("Get parent of process %d's user namespace: %w", pid, err)
	}
	parentF := os.NewFile(uintptr(parent), "parent")
	if !below(parent, clientNs) {
		dirF.Close()
		parentF.Close()
		return nil, nil, 0, fmt.Errorf("Process %d's user namespace isn't below the client's", pid)
	}
	return parentF, dirF, pid, nil
}

// fd 4 is the /proc directory of the target. The kernel takes a map in a single write
func writeMap(kind string) error {
	idMap, err := io.ReadAll(os.Stdin)
	if err != nil {
		return fmt.Errorf("Read map: %w", err)
	}
	fd, err := unix.Openat(4, kind+"_map", unix.O_WRONLY|unix.O_CLOEXEC, 0)
	if err != nil {
		return fmt.Errorf("Open %s_map: %w", kind, err)
	}
	defer unix.Close(fd)
	if _, err := unix.Write(fd, idMap); err != nil {
		return fmt.Errorf("Write %s_map: %w", kind, err)
	}
	return nil
}

func openUserns(pidfd, uid int) (int, int, error) { return openNs(pidfd, uid, "user") }

func openNs(pidfd, uid int, kind string) (int, int, error) {
	pid, err := proc.PidOf(pidfd)
	if err != nil {
		return -1, 0, err
	}
	var st unix.Stat_t
	if err := unix.Stat("/proc/"+strconv.Itoa(pid), &st); err != nil {
		return -1, 0, fmt.Errorf("Stat process %d: %w", pid, err)
	}
	if int(st.Uid) != uid {
		return -1, 0, fmt.Errorf("Process %d belongs to uid %d, not %d", pid, st.Uid, uid)
	}
	fd, err := unix.Open("/proc/"+strconv.Itoa(pid)+"/ns/"+kind, unix.O_RDONLY|unix.O_CLOEXEC, 0)
	if err != nil {
		return -1, 0, fmt.Errorf("Open %s namespace of %d: %w", kind, pid, err)
	}
	// The pidfd outlives a recycled pid, so a successful signal 0 means the checks above were about this process
	if err := unix.PidfdSendSignal(pidfd, 0, nil, 0); err != nil {
		unix.Close(fd)
		return -1, 0, fmt.Errorf("Process %d exited: %w", pid, err)
	}
	return fd, pid, nil
}

func sameNs(fd int, path string) (bool, error) {
	var a, b unix.Stat_t
	if err := unix.Fstat(fd, &a); err != nil {
		return false, fmt.Errorf("Stat namespace: %w", err)
	}
	if err := unix.Stat(path, &b); err != nil {
		return false, fmt.Errorf("Stat %s: %w", path, err)
	}
	return a.Ino == b.Ino && a.Dev == b.Dev, nil
}

// Whether user namespace ancestor is ns or one of ns's ancestors
func below(ns, ancestor int) bool {
	cur, err := unix.Dup(ns)
	if err != nil {
		return false
	}
	for {
		same, err := sameNs(cur, "/proc/self/fd/"+strconv.Itoa(ancestor))
		if err != nil || same {
			unix.Close(cur)
			return same
		}
		next, err := unix.IoctlRetInt(cur, unix.NS_GET_PARENT)
		unix.Close(cur)
		if err != nil {
			return false
		}
		cur = next
	}
}
