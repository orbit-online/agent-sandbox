package main

import (
	"encoding/json"
	"fmt"
	"os/exec"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/hostcmd"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mounts"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/schema"
)

type capability struct {
	Name        string
	Type        string
	Description string
	Title       string
	Params      map[string]json.RawMessage
	Exclusive   bool
	Commands    map[string]*hostcmd.Command
	// Folders: the ceiling
	Sources []mounts.Source
	// Host sockets: the host socket, or none with an instances glob, whose matches are the sockets
	Path          string
	glob, globArg string
	GrantedBy     string
	grantor       *capability

	schemas map[string]*schema.Schema

	// Held while a request looks for a grant covering it
	covered sync.Mutex
	slotsMu sync.Mutex
	slots   map[string]chan struct{}
	// How many grants of this daemon hold each exclusive lock: a once grant may hold one beside another grant
	locksMu sync.Mutex
	locks   map[string]int
	// Cached for a few seconds, so a sandbox asking again and again doesn't glob each time
	listMu   sync.Mutex
	listed   json.RawMessage
	listErr  error
	listedAt time.Time
}

var callSlots = make(chan struct{}, 4)

// The notification shows a string parameter whole, unless it is opaque
const maxParam = 200

func (c *capability) id() string { return c.Name }

func (c *capability) check() error {
	c.schemas = map[string]*schema.Schema{}
	for k, raw := range c.Params {
		s, err := schema.Parse(raw)
		if err != nil {
			return fmt.Errorf("%s: parameter %s: %w", c.Name, k, err)
		}
		// A parameter is quoted in the notification's summary: one line, one value
		if s.Type == "array" || s.Multiline {
			return fmt.Errorf("%s: parameter %s can't be an array or multiline", c.Name, k)
		}
		c.schemas[k] = s
	}
	k := c.kind()
	if k == nil {
		return fmt.Errorf("%s has type %q, not command, socket, attach or port", c.Name, c.Type)
	}
	return k.check(c)
}

// Re-encoded canonically, so equal requests compare equal
func (c *capability) validate(raw json.RawMessage) (json.RawMessage, error) {
	params, err := schema.DecodeObject(raw)
	if err != nil {
		return nil, fmt.Errorf("Parameters aren't an object: %w", err)
	}
	for k, v := range params {
		s, ok := c.schemas[k]
		if !ok {
			return nil, fmt.Errorf("%s takes no parameter %q", c.id(), k)
		}
		if err := s.CheckValue(v, maxParam); err != nil {
			return nil, fmt.Errorf("Parameter %s of %s: %w", k, c.id(), err)
		}
		params[k] = schema.Canonical(v)
	}
	return json.Marshal(params) // maps marshal with sorted keys
}

func (c *capability) describe(params json.RawMessage) string {
	if c.Type == "command" {
		if v := c.boundValues(params); v != "" {
			return c.Title + " " + v
		}
		return c.Title
	}
	var m map[string]any
	_ = json.Unmarshal(params, &m)
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := make([]string, len(keys))
	// Quoted, so a value can't pass itself off as more parameters or text of the notification's own
	for i, k := range keys {
		if v, ok := m[k].(string); ok && c.schemas[k].Opaque {
			parts[i] = k + "=" + schema.OpaqueDigest(v)
		} else if ok {
			parts[i] = fmt.Sprintf("%s=%q", k, v)
		} else {
			parts[i] = fmt.Sprintf("%s=%v", k, m[k])
		}
	}
	desc := c.Description
	if desc == "" {
		desc = c.id()
	}
	if len(parts) == 0 {
		return desc
	}
	return desc + " (" + strings.Join(parts, ", ") + ")"
}

// Sandbox names can't contain _, so the prefix of no sandbox starts that of another
func unitPrefix(sandbox string) string {
	return "perm-" + sandbox + "_"
}

func stopAllCalls(sandbox string) {
	_ = exec.Command(systemctl, "--user", "stop", unitPrefix(sandbox)+"*").Run()
}
