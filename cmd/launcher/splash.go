package main

import (
	"bufio"
	"encoding/json"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"sync"
)

// sandbox-splash of the permissions-window package
type splash struct {
	aborted   chan struct{}
	continued chan struct{}
	gone      chan struct{}

	mu  sync.Mutex
	cmd *exec.Cmd
	in  io.WriteCloser
	enc *json.Encoder
}

// The splash keeps what a line leaves out
type splashState struct {
	Dark     *bool    `json:"dark,omitempty"`
	Text     string   `json:"text,omitempty"`
	Progress *float64 `json:"progress,omitempty"` // 0 to 1; none for a step of unknown length
	Error    string   `json:"error,omitempty"`    // Shown until the user closes the window
	Warning  *string  `json:"warning,omitempty"`  // Shown, the start held, until the user goes on; "" ends it
	Host     *string  `json:"host,omitempty"`     // The host side's warnings and errors, beneath the error or warning
	Log      string   `json:"log,omitempty"`      // The app's last output, beneath those
	Activate string   `json:"activate,omitempty"` // An xdg-activation token: the window to the front
}

func showSplash(cfg *config) *splash {
	s := &splash{aborted: make(chan struct{}), continued: make(chan struct{}, 1), gone: make(chan struct{})}
	if len(cfg.Splash) == 0 {
		close(s.gone)
		return s
	}
	cmd := exec.Command(cfg.Splash[0], append(cfg.Splash[1:], "--app-id="+cfg.AppID)...)
	cmd.Stderr = os.Stderr
	in, err := cmd.StdinPipe()
	var out io.ReadCloser
	if err == nil {
		out, err = cmd.StdoutPipe()
	}
	if err == nil {
		err = cmd.Start()
	}
	if err != nil {
		slog.Warn("No splash", "err", err)
		close(s.gone)
		return s
	}
	s.cmd, s.in, s.enc = cmd, in, json.NewEncoder(in)
	go func() {
		defer close(s.gone)
		lines := bufio.NewScanner(out)
		aborted := false
		for lines.Scan() {
			switch lines.Text() {
			case "abort":
				if !aborted {
					aborted = true
					close(s.aborted)
				}
			case "continue":
				select {
				case s.continued <- struct{}{}:
				default:
				}
			}
		}
	}()
	return s
}

func (s *splash) send(st splashState) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.enc != nil && s.enc.Encode(st) != nil {
		// It went away: the user closed it, or it failed
		s.enc = nil
	}
}

func (s *splash) step(text string, progress *float64) {
	s.send(splashState{Text: text, Progress: progress})
}

func (s *splash) up() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.enc != nil
}

func (s *splash) dark(dark bool) { s.send(splashState{Dark: &dark}) }

// Holds the start of the helper until it returns
func (s *splash) warn(text, detail string) {
	if !s.up() {
		return
	}
	s.send(splashState{Warning: &text, Host: &detail})
	select {
	case <-s.continued:
	case <-s.aborted:
	case <-s.gone:
	}
	none := ""
	s.send(splashState{Warning: &none, Host: &none})
}

// Its stdin closing tells it to quit
func (s *splash) close() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.cmd == nil {
		return
	}
	s.in.Close()
	s.cmd.Wait()
	s.cmd, s.enc = nil, nil
}

func (s *splash) fail(msg, host, log string) {
	s.send(splashState{Error: msg, Host: &host, Log: log})
	s.mu.Lock()
	cmd := s.cmd
	s.mu.Unlock()
	if cmd != nil {
		cmd.Wait()
	}
}
