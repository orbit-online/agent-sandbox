package main

import (
	"encoding/json"
)

type kind interface {
	// After the schemas of the parameters are parsed
	check(c *capability) error
	// Before anything else is checked
	usable(b *broker) error
	// Refuses a request the type can't grant
	describe(b *broker, c *capability, params json.RawMessage) (string, error)
	// Before the standing grants
	start(b *broker, c *capability)
	// Before the grant is recorded: on an error nothing of it is left
	live(b *broker, g *grant) error
	// Once the grant ended and its connections closed
	end(b *broker, g *grant, why string)
	scope(c *capability, params json.RawMessage) (scope, bounds string)
	info(c *capability, i *capabilityInfo)
}

var kinds = map[string]kind{"command": commandKind{}, "socket": socketKind{}, "attach": attachKind{}, "port": portKind{}}

func (c *capability) kind() kind { return kinds[c.Type] }

type baseKind struct{}

func (baseKind) check(*capability) error { return nil }
func (baseKind) usable(*broker) error    { return nil }
func (baseKind) describe(_ *broker, c *capability, params json.RawMessage) (string, error) {
	return c.describe(params), nil
}
func (baseKind) start(*broker, *capability)                                {}
func (baseKind) live(*broker, *grant) error                                { return nil }
func (baseKind) end(*broker, *grant, string)                               {}
func (baseKind) scope(*capability, json.RawMessage) (scope, bounds string) { return "", "" }
func (baseKind) info(*capability, *capabilityInfo)                         {}
