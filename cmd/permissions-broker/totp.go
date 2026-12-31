package main

import (
	"encoding/base32"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/wire"
	"github.com/pquerna/otp/totp"
	"golang.org/x/sys/unix"
)

type ticket struct {
	ID         string          `json:"id"`
	Capability string          `json:"capability"`
	Params     json.RawMessage `json:"params"`
	Reason     string          `json:"reason"`
	Lease      string          `json:"lease"`
	Scope      string          `json:"scope,omitempty"`
	Summary    string          `json:"summary"`
	Expires    time.Time       `json:"expires"`
}

func (b *broker) prepare(t *ticket) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	now := b.now()
	if b.tickets == nil {
		b.tickets = make(map[string]*ticket)
	}
	for id, old := range b.tickets {
		if !now.Before(old.Expires) {
			delete(b.tickets, id)
		}
	}
	if len(b.tickets) >= maxAsking {
		return errors.New("Too many pending TOTP requests")
	}
	t.ID = randomID()
	t.Expires = now.Add(wire.AskTimeout)
	b.tickets[t.ID] = t
	return nil
}

func (b *broker) approve(id, code string) (*ticket, error) {
	b.mu.Lock()
	t := b.tickets[id]
	delete(b.tickets, id)
	b.mu.Unlock()
	if t == nil || !b.now().Before(t.Expires) {
		return nil, errors.New("Unknown or expired TOTP request")
	}
	if err := b.consume(code, t.Expires); err != nil {
		return nil, err
	}
	return t, nil
}

type attempts struct {
	Step     int64
	Failures int
	Retry    time.Time
}

func (b *broker) totpReady() bool {
	if !b.cfg.TOTP {
		return false
	}
	d, err := os.Open(filepath.Join(b.cfg.StateRoot, ".totp"))
	if err != nil {
		return false
	}
	defer d.Close()
	_, err = readTOTPSecret(d)
	return err == nil
}

func readTOTPSecret(d *os.File) (string, error) {
	info, err := d.Stat()
	if err != nil || !info.IsDir() || info.Mode().Perm()&0077 != 0 {
		return "", errors.New("TOTP needs a private host directory")
	}
	raw, err := os.ReadFile(filepath.Join(d.Name(), "secret"))
	if err != nil {
		return "", err
	}
	secret := strings.TrimSpace(string(raw))
	key, err := base32.StdEncoding.WithPadding(base32.NoPadding).DecodeString(secret)
	if err != nil || len(key) < 20 {
		return "", errors.New("Invalid TOTP secret")
	}
	return secret, nil
}

// Launchers share the authenticator. Lock the directory because renaming the state file replaces its inode.
func (b *broker) consume(code string, expires time.Time) error {
	dir := filepath.Join(b.cfg.StateRoot, ".totp")
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	if err := unix.Flock(int(d.Fd()), unix.LOCK_EX); err != nil {
		return err
	}
	secret, err := readTOTPSecret(d)
	if err != nil {
		return err
	}
	path := filepath.Join(dir, "attempts")
	var a attempts
	data, err := os.ReadFile(path)
	if err == nil {
		if err = json.Unmarshal(data, &a); err != nil {
			return errors.New("Invalid TOTP state")
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	now := b.now()
	step := now.Unix() / 30
	if !now.Before(expires) || now.Before(a.Retry) || step+1 <= a.Step {
		return errors.New("TOTP unavailable, wait for a fresh code and prepare again")
	}
	// Skew checks return only a boolean. Record the matched step, even when the phone is ahead.
	var matched int64
	for candidate := step + 1; candidate >= step-1; candidate-- {
		ok, err := totp.ValidateCustom(code, secret, time.Unix(candidate*30, 0), totp.ValidateOpts{Period: 30, Digits: 6})
		if ok && err == nil && matched == 0 {
			matched = candidate
		}
	}
	if matched != 0 && matched <= a.Step {
		return errors.New("TOTP already used, wait for a fresh code and prepare again")
	}
	if matched != 0 {
		a = attempts{Step: matched}
	} else {
		a.Failures = min(a.Failures+1, 10)
		a.Retry = now.Add(time.Second * 5 << (a.Failures - 1))
	}
	if err := a.save(d, path); err != nil {
		return err
	}
	if matched == 0 {
		return errors.New("Invalid TOTP code")
	}
	return nil
}

func (a attempts) save(d *os.File, path string) error {
	f, err := os.CreateTemp(d.Name(), ".attempts-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	err = json.NewEncoder(f).Encode(a)
	if err == nil {
		err = f.Sync()
	}
	if e := f.Close(); err == nil {
		err = e
	}
	if err != nil {
		return err
	}
	if err = os.Rename(f.Name(), path); err != nil {
		return err
	}
	return d.Sync()
}
