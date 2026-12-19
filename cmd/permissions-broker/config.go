package main

import (
	"encoding/json"
	"fmt"
	"os"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mounts"
)

type config struct {
	Agent           string           `json:"agent"`
	AppID           string           `json:"appId"`
	Sandbox         string           `json:"sandbox"`
	GrantDir        string           `json:"grantDir"`
	ControlSocket   string           `json:"controlSocket"`
	Unit            string           `json:"unit"`
	Slice           string           `json:"slice"`
	SandboxGrantDir string           `json:"sandboxGrantDir"`
	Window          []string         `json:"window"`
	Denied          []string         `json:"denied"`
	Folders         []mounts.Source  `json:"folders"`
	NetnsNetkit     string           `json:"netnsNetkit,omitempty"`
	Commands        []commandConfig  `json:"commands"`
	Sockets         []socketConfig   `json:"sockets"`
	Grants          []standingConfig `json:"grants"`
	Overview        json.RawMessage  `json:"overview,omitempty"`
}

func readConfig(path string) (config, error) {
	var cfg config
	data, err := os.ReadFile(path)
	if err != nil {
		return cfg, fmt.Errorf("Read config: %w", err)
	}
	if err := json.Unmarshal(data, &cfg); err != nil {
		return cfg, fmt.Errorf("Parse config %s: %w", path, err)
	}
	if cfg.Agent == "" {
		cfg.Agent = "The agent"
	}
	for _, p := range []*string{&cfg.GrantDir, &cfg.ControlSocket} {
		*p = os.ExpandEnv(*p)
	}
	for i := range cfg.Window {
		cfg.Window[i] = os.ExpandEnv(cfg.Window[i])
	}
	for i := range cfg.Denied {
		cfg.Denied[i] = os.ExpandEnv(cfg.Denied[i])
	}
	if cfg.Denied, err = mounts.CheckDenied(cfg.Denied); err != nil {
		return cfg, err
	}
	return cfg, nil
}

func loadCapabilities(cfg config) (map[string]*capability, error) {
	caps := map[string]*capability{}
	folders, err := foldersCap(cfg.Folders)
	if err != nil {
		return nil, err
	}
	port, err := portCap(cfg)
	if err != nil {
		return nil, err
	}
	for _, c := range []*capability{folders, port} {
		if c != nil {
			caps[c.id()] = c
		}
	}
	if err := loadCommands(cfg.Commands, caps); err != nil {
		return nil, err
	}
	if err := loadSockets(cfg.Sockets, caps); err != nil {
		return nil, err
	}
	return caps, nil
}
