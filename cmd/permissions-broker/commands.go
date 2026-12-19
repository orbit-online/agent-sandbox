package main

import (
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/hostcmd"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/hostsock"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/schema"
)

type commandConfig struct {
	Name        string                      `json:"name"`
	Description string                      `json:"description"`
	Bounding    map[string]json.RawMessage  `json:"bounding"`
	Exclusive   bool                        `json:"exclusive"`
	Commands    map[string]*hostcmd.Command `json:"commands"`
	Consent     struct {
		Title string `json:"title"`
	} `json:"consent"`
}

var commandName = regexp.MustCompile(`^[A-Za-z0-9-]+$`)

func loadCommands(cfgs []commandConfig, caps map[string]*capability) error {
	for _, cc := range cfgs {
		c := &capability{Name: cc.Name, Type: "command", Description: cc.Description, Title: cc.Consent.Title,
			Params: cc.Bounding, Exclusive: cc.Exclusive, Commands: cc.Commands}
		if err := c.check(); err != nil {
			return fmt.Errorf("Host commands %s: %w", cc.Name, err)
		}
		if _, dup := caps[c.id()]; dup {
			return fmt.Errorf("Capability %s declared twice", c.id())
		}
		caps[c.id()] = c
	}
	return nil
}

func (c *capability) checkCommands() error {
	if !commandName.MatchString(c.Name) {
		return fmt.Errorf("name %q: letters, digits and -", c.Name)
	}
	if err := hostcmd.CheckPhrase(c.Title); err != nil {
		return fmt.Errorf("consent.title: %w", err)
	}
	if len(c.Commands) == 0 {
		return fmt.Errorf("no commands")
	}
	if err := c.checkBounding(); err != nil {
		return err
	}
	for name, cmd := range c.Commands {
		if err := cmd.Check(c.Name, name, c.schemas); err != nil {
			return err
		}
	}
	return nil
}

func (c *capability) checkBounding() error {
	for name, s := range c.schemas {
		if s.Description == "" {
			return fmt.Errorf("bounding argument %s has no description: the consent names it", name)
		}
		if slices.Contains(hostcmd.ReservedArgs, name) {
			return fmt.Errorf("bounding argument %s: the broker uses that name", name)
		}
		if s.Instances != "" {
			if c.globArg != "" {
				return fmt.Errorf("instances on %s and %s: one bounding argument at most", c.globArg, name)
			}
			if strings.Count(s.Instances, "*") != 1 || strings.ContainsAny(s.Instances, "?[") || s.Type != "string" {
				return fmt.Errorf("instances of %s: a glob with one * and nothing else, on a string", name)
			}
			c.glob, c.globArg = s.Instances, name
		}
	}
	return nil
}

func expandPath(path string) string {
	path = os.ExpandEnv(path)
	if rest, ok := strings.CutPrefix(path, "~/"); ok {
		path = filepath.Join(os.Getenv("HOME"), rest)
	}
	return path
}

// By bounding value, the part of its segment the * matched: the path matched
func (c *capability) globMatches() (map[string]string, error) {
	pattern := expandPath(c.glob)
	segs := strings.Split(pattern, "/")
	i := slices.IndexFunc(segs, func(s string) bool { return strings.Contains(s, "*") })
	if i < 0 {
		return nil, fmt.Errorf("Instances of %s: no * once expanded", c.id())
	}
	prefix, suffix, _ := strings.Cut(segs[i], "*")
	matches, err := filepath.Glob(pattern)
	if err != nil {
		return nil, fmt.Errorf("Instances of %s: %w", c.id(), err)
	}
	found := map[string]string{}
	for _, m := range matches {
		ms := strings.Split(m, "/")
		if len(ms) != len(segs) {
			continue
		}
		v := strings.TrimSuffix(strings.TrimPrefix(ms[i], prefix), suffix)
		// The instance of a host socket names its address, a file name of at most MaxAddrName bytes: a value of as
		// many characters may be more bytes
		if c.Type == "socket" && (!hostsock.IsSocket(m) || len(v) > hostsock.MaxAddrName) {
			continue
		}
		if s := c.schemas[c.globArg]; v != "" && found[v] == "" && s.CheckValue(v, maxParam) == nil {
			found[v] = m
		}
	}
	return found, nil
}

func (c *capability) globInstances() (json.RawMessage, error) {
	found, err := c.globMatches()
	if err != nil {
		return nil, err
	}
	values := slices.Sorted(maps.Keys(found))
	inst := make([]map[string]string, len(values))
	for i, v := range values {
		inst[i] = map[string]string{c.globArg: v}
	}
	return json.Marshal(inst)
}

func (c *capability) boundValues(params json.RawMessage) string {
	m, _ := schema.DecodeObject(params)
	var parts []string
	for _, k := range slices.Sorted(maps.Keys(m)) {
		v, isString := m[k].(string)
		var shown string
		switch {
		case isString && c.schemas[k] != nil && c.schemas[k].Opaque:
			shown = schema.OpaqueDigest(v)
		case isString:
			// Quoted, so a value can't pass itself off as more values or text of the notification's own
			shown = strconv.Quote(v)
		default:
			shown = fmt.Sprint(m[k])
		}
		if len(m) > 1 {
			shown = k + " " + shown
		}
		parts = append(parts, shown)
	}
	return strings.Join(parts, ", ")
}

var instanceEvery = 30 * time.Second

func (b *broker) watchInstance(g *grant) {
	for {
		select {
		case <-b.clock.after(instanceEvery):
		case <-g.ended:
			return
		}
		if err := g.cap.inList(g.Params); err != nil {
			g.end("its instance went away")
			return
		}
	}
}

type commandKind struct{ baseKind }

func (commandKind) check(c *capability) error { return c.checkCommands() }

func (commandKind) scope(c *capability, params json.RawMessage) (string, string) {
	return hostcmd.Covers(c.Commands), c.boundValues(params)
}

func (commandKind) info(c *capability, i *capabilityInfo) {
	// The sandbox sees no run
	i.Commands = map[string]*hostcmd.Command{}
	for name, cmd := range c.Commands {
		v := *cmd
		v.Run = nil
		i.Commands[name] = &v
	}
	i.Title = c.Title
	i.Consent = hostcmd.ConsentItems(c.Commands)
	i.Scope = hostcmd.ScopeItems(c.Commands)
}
