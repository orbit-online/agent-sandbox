// Package wire reads, checks and writes the D-Bus messages of the proxy, within a budget of bytes and file
// descriptors.
package wire

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"

	"github.com/godbus/dbus/v5"
)

const (
	// The largest messages of the sandbox are tray icons: a 512x512 ARGB pixmap is 1 MiB. 4 MiB fits a 1024x1024
	// one and is an eighth of the 32 MiB default of dbus-daemon.
	MaxMessageSize = 4 << 20
	// SCM_MAX_FD of the kernel: one sendmsg carries no more.
	MaxMessageFDs = 253
	// Received ahead of the message that claims them.
	MaxPendingFDs = 4 * MaxMessageFDs
	// The limit of dbus-daemon and xdg-dbus-proxy.
	MaxAuthLine = 16 << 10
)

// The holder of a Message closes its file descriptors or passes them on.
type Message struct {
	*dbus.Message
	serial  uint32
	order   binary.ByteOrder
	raw     []byte
	body    []byte
	decoded bool
	fds     []int
	acct    *Account
}

// Serial shadows the one of godbus, which a message parsed here doesn't set.
func (m *Message) Serial() uint32 { return m.serial }

func (m *Message) FDs() []int { return m.fds }

func (m *Message) TakeFDs() []int {
	fds := m.fds
	m.fds = nil
	return fds
}

func (m *Message) CloseFDs() {
	m.acct.closeFDs(m.fds)
	m.fds = nil
}

// Release gives the bytes of the message back to the budget.
func (m *Message) Release() {
	if m.raw != nil {
		m.acct.give(len(m.raw), 0)
		m.raw, m.body = nil, nil
	}
}

func (m *Message) Header(f dbus.HeaderField) string {
	v, ok := m.Headers[f]
	if !ok {
		return ""
	}
	switch s := v.Value().(type) {
	case string:
		return s
	case dbus.ObjectPath:
		return string(s)
	}
	return ""
}

func (m *Message) ReplySerial() (uint32, bool) {
	v, ok := m.Headers[dbus.FieldReplySerial]
	if !ok {
		return 0, false
	}
	s, ok := v.Value().(uint32)
	return s, ok
}

// The limit keeps what a client can make the proxy decode down to what the proxy inspects. A body that isn't
// canonical stays undecoded.
func (m *Message) DecodeBody(limit int) bool {
	if m.decoded {
		return m.Body != nil
	}
	m.decoded = true
	if len(m.body) > limit || len(m.raw) == 0 {
		return false
	}
	msg, err := decode(m.raw)
	if err != nil {
		return false
	}
	sig, _ := m.Headers[dbus.FieldSignature].Value().(dbus.Signature)
	if !canonical(m.order, sig, msg.Body, m.body) {
		return false
	}
	m.Body = msg.Body
	return m.Body != nil
}

// The decoder of godbus recovers its own panics; this catches any it misses.
func decode(raw []byte) (msg *dbus.Message, err error) {
	defer func() {
		if p := recover(); p != nil {
			msg, err = nil, fmt.Errorf("Decoder panic: %v", p)
		}
	}()
	return dbus.DecodeMessageWithFDs(bytes.NewReader(raw), nil)
}

// The header is encoded again from the fields the proxy checked, so the bus routes by exactly those.
func (m *Message) Encode() ([]byte, error) {
	hdr := &dbus.Message{Type: m.Type, Flags: m.Flags, Headers: m.Headers}
	return encodeWith(hdr, m.order, m.serial, m.body)
}

func Encode(m *dbus.Message, serial uint32) ([]byte, error) {
	return encodeWith(m, binary.LittleEndian, serial, nil)
}

func encodeWith(msg *dbus.Message, order binary.ByteOrder, serial uint32, body []byte) ([]byte, error) {
	var buf bytes.Buffer
	if _, err := msg.EncodeToWithFDs(&buf, order); err != nil {
		return nil, err
	}
	out := buf.Bytes()
	order.PutUint32(out[8:12], serial)
	if body != nil {
		if len(msg.Body) != 0 {
			return nil, errors.New("Message has a body already")
		}
		order.PutUint32(out[4:8], uint32(len(body)))
		out = append(out, body...)
	}
	if len(out) > MaxMessageSize {
		return nil, fmt.Errorf("Message too long: %d bytes", len(out))
	}
	return out, nil
}
