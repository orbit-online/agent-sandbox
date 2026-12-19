package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mountinfo"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/wire"
	"golang.org/x/sys/unix"
	"pgregory.net/rapid"
)

// live-connect is nc -U for the VM tests, as the sandbox has none
func liveHelper() {
	if len(os.Args) < 3 {
		return
	}
	switch os.Args[1] {
	case "live-agent":
		liveAgent(os.Args[2])
	case "live-connect":
		conn, err := net.Dial("unix", os.Args[2])
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		go func() {
			_, _ = io.Copy(conn, os.Stdin)
			_ = conn.(*net.UnixConn).CloseWrite()
		}()
		_, _ = io.Copy(os.Stdout, conn)
	default:
		return
	}
	os.Exit(0)
}

func liveAgent(socket string) {
	var mu sync.Mutex
	var wg sync.WaitGroup
	out := json.NewEncoder(os.Stdout)
	answer := func(tag string, res response) {
		mu.Lock()
		defer mu.Unlock()
		fmt.Print(tag + " ")
		_ = out.Encode(res)
	}
	answer("ready", response{})
	held := &heldConns{conns: map[string]net.Conn{}, in: map[string]*bufio.Reader{}}
	sc := bufio.NewScanner(os.Stdin)
	sc.Buffer(make([]byte, 1<<20), 1<<20)
	for sc.Scan() {
		tag, data, _ := strings.Cut(sc.Text(), " ")
		var req wire.Request
		if err := json.Unmarshal([]byte(data), &req); err != nil {
			answer(tag, response{Error: "agent: " + err.Error()})
			continue
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			switch req.Op {
			case "mounts":
				answer(tag, agentMounts(socket))
				return
			case "connect", "probe":
				answer(tag, held.do(socket, req))
				return
			}
			answer(tag, rawCall(socket, req))
		}()
	}
	wg.Wait()
}

type heldConns struct {
	mu    sync.Mutex
	conns map[string]net.Conn
	in    map[string]*bufio.Reader
}

// connect and probe borrow fields: Grant is the key of the connection, Capability its address, Reason the line sent
func (h *heldConns) do(socket string, req wire.Request) response {
	h.mu.Lock()
	defer h.mu.Unlock()
	if req.Op == "connect" {
		conn, err := net.Dial("unix", socket[:strings.LastIndex(socket, "/")+1]+req.Capability)
		if err != nil {
			return response{Error: "dial: " + err.Error()}
		}
		h.conns[req.Grant], h.in[req.Grant] = conn, bufio.NewReader(conn)
	}
	conn := h.conns[req.Grant]
	if conn == nil {
		return response{Error: "closed: no such connection"}
	}
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	_, _ = io.WriteString(conn, req.Reason+"\n")
	line, err := h.in[req.Grant].ReadString('\n')
	_ = conn.SetDeadline(time.Time{})
	if errors.Is(err, os.ErrDeadlineExceeded) {
		return response{Error: "no answer: " + err.Error()}
	}
	if err != nil {
		conn.Close()
		delete(h.conns, req.Grant)
		return response{Error: "closed: " + err.Error()}
	}
	return response{Output: strings.TrimSuffix(line, "\n")}
}

func agentMounts(socket string) response {
	f, err := os.Open("/proc/self/mountinfo")
	if err != nil {
		return response{Error: err.Error()}
	}
	defer f.Close()
	lines, err := mountinfo.Parse(f)
	if err != nil {
		return response{Error: err.Error()}
	}
	dir := socket[:strings.LastIndex(socket, "/")+1]
	var points []string
	for _, l := range lines {
		if strings.HasPrefix(l.Point, dir) {
			points = append(points, l.Point)
		}
	}
	return response{Output: strings.Join(points, "\n")}
}

func rawCall(socket string, req wire.Request) response {
	conn, err := net.Dial("unix", socket)
	if err != nil {
		return response{Error: "dial: " + err.Error()}
	}
	defer conn.Close()
	if err := json.NewEncoder(conn).Encode(req); err != nil {
		return response{Error: "send: " + err.Error()}
	}
	var res response
	if err := json.NewDecoder(conn).Decode(&res); err != nil {
		return response{Error: "no answer: " + err.Error()}
	}
	return res
}

type liveProc struct {
	name string
	cmd  *exec.Cmd
	in   io.WriteCloser
	mu   sync.Mutex
	tags int
	wait map[string]chan response
	gone chan struct{}
}

func (lv *liveEnv) startProc(t *rapid.T, name, exe string, args ...string) *liveProc {
	cmd := exec.Command(lv.launcher, append([]string{"--exec", exe}, args...)...)
	cmd.Stderr = os.Stderr
	in, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	p := &liveProc{name: name, cmd: cmd, in: in, wait: map[string]chan response{"ready": make(chan response, 1)},
		gone: make(chan struct{})}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	go p.read(out)
	select {
	case <-p.wait["ready"]:
	case <-time.After(liveSettle):
		_ = cmd.Process.Kill()
		t.Fatalf("%s didn't start in the sandbox", name)
	}
	return p
}

func (p *liveProc) read(out io.Reader) {
	defer close(p.gone)
	sc := bufio.NewScanner(out)
	sc.Buffer(make([]byte, 1<<20), 1<<20)
	for sc.Scan() {
		tag, data, _ := strings.Cut(sc.Text(), " ")
		var res response
		if err := json.Unmarshal([]byte(data), &res); err != nil {
			res = response{Error: "unreadable answer: " + sc.Text()}
		}
		p.mu.Lock()
		ch := p.wait[tag]
		delete(p.wait, tag)
		p.mu.Unlock()
		if ch != nil {
			ch <- res
		}
	}
}

func (p *liveProc) send(req wire.Request) chan response {
	ch := make(chan response, 1)
	data, _ := json.Marshal(req)
	p.mu.Lock()
	p.tags++
	tag := strconv.Itoa(p.tags)
	p.wait[tag] = ch
	p.mu.Unlock()
	if _, err := fmt.Fprintf(p.in, "%s %s\n", tag, data); err != nil {
		ch <- response{Error: "send to " + p.name + ": " + err.Error()}
	}
	return ch
}

func (p *liveProc) do(t *rapid.T, req wire.Request) response {
	select {
	case res := <-p.send(req):
		return res
	case <-time.After(liveSettle):
		t.Fatalf("%s: no answer to %+v", p.name, req)
		return response{}
	}
}

func (p *liveProc) kill() {
	p.in.Close()
	select {
	case <-p.gone:
	case <-time.After(3 * time.Second):
		_ = p.cmd.Process.Kill()
	}
	_ = p.cmd.Wait()
}

type liveEvents struct {
	mu      sync.Mutex
	granted []string
	ended   map[string]bool
	pid     int
	stop    chan struct{}
}

func (lv *liveEnv) watch() *liveEvents {
	ev := &liveEvents{ended: map[string]bool{}, stop: make(chan struct{})}
	go func() {
		for {
			select {
			case <-ev.stop:
				return
			default:
			}
			conn, err := net.Dial("unix", lv.cfg.ControlSocket)
			if err != nil {
				time.Sleep(50 * time.Millisecond)
				continue
			}
			if _, err := conn.Write([]byte(`{"op":"watch"}` + "\n")); err != nil {
				conn.Close()
				continue
			}
			// SO_PEERCRED holds the pid of the listener at listen()
			var pid int
			if raw, err := conn.(*net.UnixConn).SyscallConn(); err == nil {
				_ = raw.Control(func(fd uintptr) {
					if cred, err := unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED); err == nil {
						pid = int(cred.Pid)
					}
				})
			}
			go func() {
				<-ev.stop
				conn.Close()
			}()
			sc := bufio.NewScanner(conn)
			for sc.Scan() {
				var e struct{ Event, ID string }
				_ = json.Unmarshal(sc.Bytes(), &e)
				ev.mu.Lock()
				switch e.Event {
				case "watching":
					ev.pid = pid
				case "granted":
					ev.granted = append(ev.granted, e.ID)
				case "ended":
					ev.ended[e.ID] = true
				}
				ev.mu.Unlock()
			}
			conn.Close()
		}
	}()
	return ev
}
