package main

import (
	"encoding/json"
	"maps"
	"slices"
	"time"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/hostcmd"
)

var (
	declVMName = `{"type": "string", "description": "the VM", "instances": "%s"}`
	declRO     = `{"type": "boolean", "description": "read-only"}`
	declScope  = `{"type": "string", "description": "its scope"}`
	declCSR    = `{"type": "string", "opaque": true, "description": "a CSR"}`
	declSlot   = `{"type": "integer", "minimum": 0, "maximum": 9, "description": "a slot"}`
	// Every keyword of the schema subset
	signArgs = map[string]string{
		"count":  `{"type": "integer", "minimum": 0, "maximum": 7679, "description": "a column"}`,
		"ratio":  `{"type": "number", "minimum": -1.5, "maximum": 2.5, "description": "a ratio"}`,
		"level":  `{"type": "number", "enum": [1, 2.5, 1000], "description": "a level"}`,
		"mode":   `{"type": "string", "enum": ["fast", "slow", "ünï"], "description": "a mode"}`,
		"tag":    `{"type": "string", "pattern": "[a-z][a-z0-9-]{0,15}", "description": "a tag"}`,
		"script": `{"type": "string", "multiline": true, "maxLength": 300, "description": "a script"}`,
		"note":   `{"type": "string", "description": "any text"}`,
		"key":    `{"type": "string", "opaque": true, "description": "a public key"}`,
		"flag":   `{"type": "boolean", "description": "a flag"}`,
		"ports": `{"type": "array", "items": {"type": "integer", "minimum": 1, "maximum": 65535, "description": "a port"},
			"maxItems": 3, "description": "ports"}`,
	}
)

func rawArgs(m map[string]string) map[string]json.RawMessage {
	out := map[string]json.RawMessage{}
	for k, v := range m {
		out[k] = json.RawMessage(v)
	}
	return out
}

type oracleCap struct {
	typ         string
	params      map[string]*decl
	commands    map[string]map[string]*decl
	instanceArg string
	exclusive   bool
	maxValidity time.Duration
}

func declsOf(raw map[string]json.RawMessage) map[string]*decl {
	out := map[string]*decl{}
	for k, v := range raw {
		out[k] = readDecl(v)
	}
	return out
}

func oracleCaps(infos []capabilityInfo) map[string]*oracleCap {
	caps := map[string]*oracleCap{}
	for _, i := range infos {
		c := &oracleCap{typ: i.Type, params: declsOf(i.Params), commands: map[string]map[string]*decl{}}
		for name, cmd := range i.Commands {
			c.commands[name] = declsOf(cmd.Arguments)
		}
		for k, d := range c.params {
			if d.Instances != "" {
				c.instanceArg = k
				// The address an instance of a host socket names: 80 characters, and 80 bytes
				if c.typ == "socket" && (d.MaxLength == nil || *d.MaxLength > 80) {
					n := 80
					d.MaxLength = &n
				}
			}
		}
		caps[i.ID] = c
	}
	return caps
}

// The capability list shows neither exclusive nor maxValidity
func worldOracle(caps map[string]*capability) map[string]*oracleCap {
	var infos []capabilityInfo
	for _, id := range slices.Sorted(maps.Keys(caps)) {
		c := caps[id]
		i := capabilityInfo{ID: id, Type: c.Type, Params: c.Params, Commands: map[string]*hostcmd.Command{}}
		for name, cmd := range c.Commands {
			i.Commands[name] = &hostcmd.Command{Arguments: cmd.Arguments}
		}
		infos = append(infos, i)
	}
	out := oracleCaps(infos)
	out[capVM].exclusive = true
	out[capToken].maxValidity = maxValidity
	return out
}
