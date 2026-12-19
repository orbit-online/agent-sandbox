package main

import (
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"os"
	"path/filepath"
	"strings"
	"time"
)

func warnSocket(unit string) string {
	return filepath.Join(runtimeDir(), unit+".warn")
}

const warnMax = 32 << 10

// Text is what the sandbox starts without, Detail what went wrong in the words of what failed
type warning struct {
	Text   string `json:"text"`
	Detail string `json:"detail,omitempty"`
}

func acknowledge(unit string, warnings []warning) {
	for _, w := range warnings {
		slog.Warn("Warning", "text", w.Text, "detail", w.Detail)
	}
	c, err := net.Dial("unix", warnSocket(unit))
	if err != nil {
		slog.Warn("No splash to acknowledge the warnings on", "err", err)
		return
	}
	defer c.Close()
	data, _ := json.Marshal(warnings)
	if _, err := c.Write(data); err != nil {
		slog.Warn("Send the warnings", "err", err)
		return
	}
	c.(*net.UnixConn).CloseWrite()
	// supervise closes once the user acknowledged
	io.Copy(io.Discard, c)
}

type warnings struct {
	ln   net.Listener
	path string
}

func listenWarnings(cfg *config, sp *splash) *warnings {
	w := &warnings{path: warnSocket(cfg.Unit)}
	if err := os.MkdirAll(filepath.Dir(w.path), 0o700); err != nil {
		slog.Warn("No warnings on the splash", "err", err)
		return w
	}
	os.Remove(w.path)
	ln, err := net.Listen("unix", w.path)
	if err != nil {
		slog.Warn("No warnings on the splash", "err", err)
		return w
	}
	w.ln = ln
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go serveWarning(c, sp)
		}
	}()
	return w
}

func serveWarning(c net.Conn, sp *splash) {
	defer c.Close()
	c.SetReadDeadline(time.Now().Add(5 * time.Second))
	data, err := io.ReadAll(io.LimitReader(c, warnMax))
	if err != nil && !errors.Is(err, os.ErrDeadlineExceeded) {
		slog.Warn("Read a warning", "err", err)
	}
	var ws []warning
	if err := json.Unmarshal(data, &ws); err != nil {
		ws = []warning{{Text: "Something the sandbox needs failed on the host, so it starts without it (" +
			"the warning didn't arrive whole: " + err.Error() + ")."}}
	}
	var texts, details []string
	for _, w := range ws {
		texts = append(texts, w.Text)
		if w.Detail != "" {
			details = append(details, w.Detail)
		}
	}
	text, detail := strings.Join(texts, "\n\n"), strings.Join(details, "\n\n")
	slog.Warn("The start goes on with a warning", "text", text, "detail", detail)
	sp.warn(text, detail)
}

func (w *warnings) close() {
	if w.ln != nil {
		w.ln.Close()
		os.Remove(w.path)
	}
}
