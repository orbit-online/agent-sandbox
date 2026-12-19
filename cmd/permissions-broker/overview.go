package main

import (
	"encoding/json"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mountinfo"
)

// The launch leaves out an optional bind or a device the host lacks
func (b *broker) overviewState() json.RawMessage {
	if len(b.cfg.Overview) == 0 || b.sb == nil {
		return b.cfg.Overview
	}
	lines, err := b.sb.Mountinfo()
	if err != nil {
		return b.cfg.Overview
	}
	return withAbsent(b.cfg.Overview, lines)
}

func withAbsent(overview json.RawMessage, lines []mountinfo.Line) json.RawMessage {
	var o map[string]json.RawMessage
	if err := json.Unmarshal(overview, &o); err != nil || o == nil {
		return overview
	}
	var mounts []struct {
		Path     string `json:"path"`
		Optional bool   `json:"optional"`
	}
	var devices []string
	if raw, ok := o["mounts"]; ok {
		_ = json.Unmarshal(raw, &mounts)
	}
	if raw, ok := o["devices"]; ok {
		_ = json.Unmarshal(raw, &devices)
	}
	mounted := make(map[string]bool, len(lines))
	for _, l := range lines {
		mounted[l.Point] = true
	}
	absent := []string{}
	for _, m := range mounts {
		if m.Optional && !mounted[m.Path] {
			absent = append(absent, m.Path)
		}
	}
	for _, d := range devices {
		if !mounted[d] {
			absent = append(absent, d)
		}
	}
	o["absent"], _ = json.Marshal(absent)
	out, err := json.Marshal(o)
	if err != nil {
		return overview
	}
	return out
}
