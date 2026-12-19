package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/orbit-online/agent-sandbox/cmd/dbus-proxy/internal/rules"
	"golang.org/x/sys/unix"
)

// With DBUS_PROXY_MAIN set the test binary is the proxy, for the tests of its command line; with DBUS_PROXY_LAZY it
// is the activatable service the bus of TestProxyMachine starts.
func TestMain(m *testing.M) {
	if os.Getenv("DBUS_PROXY_LAZY") != "" {
		lazyHelper()
	}
	if os.Getenv("DBUS_PROXY_MAIN") != "" {
		if n, err := strconv.ParseUint(os.Getenv("DBUS_PROXY_NOFILE"), 10, 64); err == nil {
			rl := unix.Rlimit{Cur: n, Max: n}
			if err := unix.Setrlimit(unix.RLIMIT_NOFILE, &rl); err != nil {
				panic(err)
			}
		}
		main()
		os.Exit(0)
	}
	os.Exit(m.Run())
}

// Anyone may send unrequested replies, so the proxy is what refuses them. Calls don't time out: the NoReply errors of
// the bus would take calls off the pending count of the proxy.
const busConfig = `<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:path=%s</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
    <allow send_requested_reply="false" send_type="method_return"/>
    <allow send_requested_reply="false" send_type="error"/>
    <allow receive_requested_reply="false" receive_type="method_return"/>
    <allow receive_requested_reply="false" receive_type="error"/>
  </policy>
  <limit name="max_replies_per_connection">50000</limit>
  <limit name="reply_timeout">3600000</limit>
  <limit name="max_message_unix_fds">253</limit>
  <limit name="max_incoming_unix_fds">100000</limit>
  <limit name="max_outgoing_unix_fds">100000</limit>
</busconfig>
`

func startBus(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	sock := filepath.Join(dir, "bus")
	conf := filepath.Join(dir, "bus.conf")
	if err := os.WriteFile(conf, []byte(fmt.Sprintf(busConfig, sock)), 0o600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("dbus-daemon", "--config-file="+conf, "--nofork", "--nopidfile")
	cmd.Stderr = os.Stderr
	runBus(t, cmd)
	return "unix:path=" + sock
}

type fatalCleaner interface {
	Fatalf(format string, args ...any)
	Cleanup(func())
}

// The socket file appears at bind(), before listen(), when a connect is still refused; --print-address writes the
// address only once the bus listens.
func runBus(t fatalCleaner, cmd *exec.Cmd) {
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatalf("Pipe: %v", err)
	}
	defer r.Close()
	cmd.Args = append(cmd.Args, "--print-address=3")
	cmd.ExtraFiles = []*os.File{w}
	err = cmd.Start()
	w.Close()
	if err != nil {
		t.Fatalf("Start dbus-daemon: %v", err)
	}
	t.Cleanup(func() { cmd.Process.Kill(); cmd.Wait() })
	r.SetReadDeadline(time.Now().Add(busStartTimeout))
	if _, err := bufio.NewReader(r).ReadString('\n'); err != nil {
		t.Fatalf("dbus-daemon's address: %v", err)
	}
}

// Bounds a failure only.
const busStartTimeout = 60 * time.Second

func waitFor(t *testing.T, ok func() bool) {
	t.Helper()
	for i := 0; i < 500; i++ {
		if ok() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("Timed out waiting")
}

func policy(name, p string) string { return fmt.Sprintf(`%q: {"policy": %q}`, name, p) }

func ruled(name, kind, rule string) string { return fmt.Sprintf(`%q: {%q: [%q]}`, name, kind, rule) }

func config(entries ...string) string { return "{" + strings.Join(entries, ", ") + "}" }

func configFile(t *testing.T, entries ...string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "config.json")
	if err := os.WriteFile(path, []byte(config(entries...)), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func startProxy(t *testing.T, bus string, entries ...string) string {
	t.Helper()
	return startProxyWith(t, bus, nil, entries...)
}

func startProxyWith(t *testing.T, bus string, tweak func(*Proxy), entries ...string) string {
	t.Helper()
	sock := filepath.Join(t.TempDir(), "proxy")
	rs, err := rules.Decode([]byte(config(entries...)))
	if err != nil {
		t.Fatal(err)
	}
	p, err := NewProxy(bus, rules.New(rs))
	if err != nil {
		t.Fatal(err)
	}
	if tweak != nil {
		tweak(p)
	}
	l, err := listen(sock)
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() { p.Serve(l); close(done) }()
	t.Cleanup(func() { l.Close(); <-done })
	return "unix:path=" + sock
}

func connect(t *testing.T, addr string) *dbus.Conn {
	t.Helper()
	conn, err := dbus.Dial(addr)
	if err != nil {
		t.Fatalf("Dial %s: %v", addr, err)
	}
	t.Cleanup(func() { conn.Close() })
	if err := conn.Auth(nil); err != nil {
		t.Fatalf("Auth: %v", err)
	}
	if err := conn.Hello(); err != nil {
		t.Fatalf("Hello: %v", err)
	}
	return conn
}

// Close of godbus closes the eavesdrop channel but leaves it set, so a message its reader took just before would be
// sent on it, a panic (v5.2.4). Once Eavesdrop(nil) returns no reader holds ch, so it is closed here, ending a range
// over it.
func detachOnCleanup(t *testing.T, conn *dbus.Conn, ch chan *dbus.Message) {
	conn.Eavesdrop(ch)
	t.Cleanup(func() {
		conn.Eavesdrop(nil)
		close(ch)
	})
}

type testObj struct{}

func (testObj) Echo(s string) (string, *dbus.Error) { return s, nil }
func (testObj) Other(string) (string, *dbus.Error)  { return "other", nil }

func (testObj) ReadFD(fd dbus.UnixFD) (string, *dbus.Error) {
	f := os.NewFile(uintptr(fd), "fd")
	defer f.Close()
	b := make([]byte, 64)
	n, _ := f.Read(b)
	return string(b[:n]), nil
}

func (testObj) GiveFD() (dbus.UnixFD, *dbus.Error) {
	r, w, err := os.Pipe()
	if err != nil {
		return 0, dbus.MakeFailedError(err)
	}
	w.Write([]byte("from service"))
	w.Close()
	return dbus.UnixFD(r.Fd()), nil
}

const (
	svcName  = "org.test.Svc"
	svcIface = "org.test.Iface"
)

func startService(t *testing.T, bus string, names ...string) *dbus.Conn {
	t.Helper()
	conn := connect(t, bus)
	for _, p := range []dbus.ObjectPath{"/org/test", "/org/test/sub/obj", "/other"} {
		if err := conn.Export(testObj{}, p, svcIface); err != nil {
			t.Fatal(err)
		}
	}
	for _, n := range append([]string{svcName}, names...) {
		if r, err := conn.RequestName(n, dbus.NameFlagDoNotQueue); err != nil || r != dbus.RequestNameReplyPrimaryOwner {
			t.Fatalf("RequestName %s: %v %v", n, r, err)
		}
	}
	return conn
}

func call(conn *dbus.Conn, dest string, path dbus.ObjectPath, method string, args ...any) (*dbus.Call, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	c := conn.Object(dest, path).CallWithContext(ctx, method, 0, args...)
	return c, c.Err
}

func errName(err error) string {
	var de dbus.Error
	if errors.As(err, &de) {
		return de.Name
	}
	if err != nil {
		return "other: " + err.Error()
	}
	return ""
}

func wantErr(t *testing.T, what string, err error, name string) {
	t.Helper()
	if got := errName(err); got != name {
		t.Errorf("%s: got error %q, want %q", what, got, name)
	}
}

func busCallOn(conn *dbus.Conn, method string, args ...any) error {
	_, err := call(conn, busName, busPath, busIface+"."+method, args...)
	return err
}

func hasOwner(t *testing.T, conn *dbus.Conn, name string) bool {
	t.Helper()
	var ok bool
	c, err := call(conn, busName, busPath, busIface+".NameHasOwner", name)
	if err != nil {
		t.Fatalf("NameHasOwner: %v", err)
	}
	c.Store(&ok)
	return ok
}

func listNames(t *testing.T, conn *dbus.Conn) string {
	t.Helper()
	var names []string
	c, err := call(conn, busName, busPath, busIface+".ListNames")
	if err != nil {
		t.Fatalf("ListNames: %v", err)
	}
	c.Store(&names)
	return " " + strings.Join(names, " ") + " "
}

func signals(conn *dbus.Conn, wait time.Duration) func() []*dbus.Signal {
	ch := make(chan *dbus.Signal, 64)
	conn.Signal(ch)
	return func() []*dbus.Signal {
		var out []*dbus.Signal
		deadline := time.After(wait)
		for {
			select {
			case s := <-ch:
				out = append(out, s)
			case <-deadline:
				return out
			}
		}
	}
}

func dialRaw(t *testing.T, addr string) *net.UnixConn {
	t.Helper()
	conn, err := net.DialUnix("unix", nil, &net.UnixAddr{Name: strings.TrimPrefix(addr, "unix:path="), Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	conn.SetDeadline(time.Now().Add(5 * time.Second))
	return conn
}
