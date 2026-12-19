package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"time"
)

func (c *capability) listInstances() (json.RawMessage, error) {
	if c.Type == "attach" {
		return json.Marshal(c.Sources)
	}
	if c.glob == "" {
		return nil, nil
	}
	c.listMu.Lock()
	defer c.listMu.Unlock()
	if time.Since(c.listedAt) < 5*time.Second {
		return c.listed, c.listErr
	}
	c.listed, c.listErr = c.globInstances()
	c.listedAt = time.Now()
	return c.listed, c.listErr
}

// Folders have none: a request may name a folder beneath a source, and the ceiling decides
func (c *capability) instancesOf(params json.RawMessage) ([]map[string]any, error) {
	if c.glob == "" || c.Type == "attach" {
		return nil, nil
	}
	listed, err := c.listInstances()
	if err != nil {
		return nil, err
	}
	var instances []map[string]any
	dec := json.NewDecoder(bytes.NewReader(listed))
	dec.UseNumber()
	if err := dec.Decode(&instances); err != nil {
		return nil, fmt.Errorf("Instances of %s: not an array of objects: %w", c.id(), err)
	}
	var p map[string]any
	dec = json.NewDecoder(bytes.NewReader(params))
	dec.UseNumber()
	_ = dec.Decode(&p)
	var matched []map[string]any
	for _, inst := range instances {
		match := true
		for k, v := range inst {
			if pv, ok := p[k]; !ok || !reflect.DeepEqual(pv, v) {
				match = false
				break
			}
		}
		if match {
			matched = append(matched, inst)
		}
	}
	if len(matched) == 0 {
		return nil, refusef(refInstance, "%s has no such instance: see list", c.id())
	}
	return matched, nil
}

func (c *capability) inList(params json.RawMessage) error {
	_, err := c.instancesOf(params)
	return err
}

// Locks the instance, whatever other parameters (a mode) a request carries
func (c *capability) exclusiveLock(sandbox string, params json.RawMessage) (func(), error) {
	if !c.Exclusive {
		return func() {}, nil
	}
	instances, err := c.instancesOf(params)
	if err != nil {
		return nil, err
	}
	keys := []json.RawMessage{params}
	if len(instances) > 0 {
		keys = nil
		for _, inst := range instances {
			key, _ := json.Marshal(inst) // sorted keys
			keys = append(keys, key)
		}
	}
	dir := lockDir()
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	c.locksMu.Lock()
	defer c.locksMu.Unlock()
	if c.locks == nil {
		c.locks = map[string]int{}
	}
	// Shared only by grants with the same parameters (a once grant beside another): other parameters are another
	// client of the instance. By sandbox too: tests run two on one capability
	lockKey := func(name string) string { return sandbox + "\x00" + name + "\x00" + string(params) }
	var taken []string
	// Under c.locksMu
	drop := func() {
		for _, name := range taken {
			if c.locks[lockKey(name)]--; c.locks[lockKey(name)] == 0 {
				delete(c.locks, lockKey(name))
				_ = os.Remove(name)
			}
		}
	}
	for _, key := range keys {
		name := filepath.Join(dir, strings.ReplaceAll(c.id(), "/", "_")+"-"+hashOf(key))
		// The file is the lock: a count without it (a cleanup removed it) starts over
		if data, err := os.ReadFile(name); err != nil || string(data) != sandbox+"\n" {
			delete(c.locks, lockKey(name))
		}
		if c.locks[lockKey(name)] == 0 {
			err := createWith(name, sandbox+"\n")
			if errors.Is(err, os.ErrExist) {
				drop()
				holder, _ := os.ReadFile(name)
				if h := strings.TrimSpace(string(holder)); h != "" {
					return nil, refusef(refHeld, "Granted to the sandbox %s already", h)
				}
				return nil, refusef(refHeld, "Granted to another sandbox already")
			}
			if err != nil {
				drop()
				return nil, err
			}
		}
		c.locks[lockKey(name)]++
		taken = append(taken, name)
	}
	return func() {
		c.locksMu.Lock()
		defer c.locksMu.Unlock()
		drop()
	}, nil
}

// Linked into place once written: created empty and written after, a lock would look like the lock of another daemon
// in the making, which no removeLocks may remove
func createWith(name, data string) error {
	f, err := os.CreateTemp(filepath.Dir(name), ".new-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.WriteString(data)
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return err
	}
	return os.Link(f.Name(), name)
}

// No sandbox reaches it: the module refuses binds there, and host sockets refuse it. No file of a sandbox there is
// named locks: theirs start with the name of the sandbox and end with a suffix
func lockDir() string {
	return filepath.Join(os.Getenv("XDG_RUNTIME_DIR"), "agent-sandbox", "locks")
}

func removeLocks(sandbox string) {
	dir := lockDir()
	entries, _ := os.ReadDir(dir)
	for _, e := range entries {
		path := filepath.Join(dir, e.Name())
		if strings.HasPrefix(e.Name(), ".new-") {
			continue
		}
		if data, err := os.ReadFile(path); err == nil && len(data) > 0 && strings.TrimSpace(string(data)) == sandbox {
			_ = os.Remove(path)
		}
	}
}
