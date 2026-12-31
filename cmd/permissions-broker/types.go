package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"sync"
	"time"

	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/hostcmd"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/mounts"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/notify"
	"github.com/orbit-online/agent-sandbox/cmd/permissions-broker/internal/wire"
)

const (
	maxRefusals = 3
	blockFor    = 2 * time.Minute
	maxAsking   = 4
	maxReason   = 300
	maxLog      = 200
	maxConns    = 64
	maxRequest  = 1 << 20
)

var readTimeout = 10 * time.Second

type response struct {
	TOTP         bool             `json:"totp,omitempty"`
	Ticket       *ticket          `json:"ticket,omitempty"`
	Error        string           `json:"error,omitempty"`
	Refused      refusal          `json:"refused,omitempty"`
	Grant        *grant           `json:"grant,omitempty"`
	Output       string           `json:"output,omitempty"`
	Mime         string           `json:"mime,omitempty"`
	Data         []byte           `json:"data,omitempty"`
	Grants       []*grant         `json:"grants,omitempty"`
	Capabilities []capabilityInfo `json:"capabilities,omitempty"`
	Pending      []*pending       `json:"pending,omitempty"`
	Holders      []mounts.Holder  `json:"holders,omitempty"`
	Log          []logEntry       `json:"log,omitempty"`
	Standing     []standingGrant  `json:"standing,omitempty"`
	Overview     json.RawMessage  `json:"overview,omitempty"`
	Agent        string           `json:"agent,omitempty"`
	Held         []held           `json:"held,omitempty"`
	Calls        []callRecord     `json:"calls,omitempty"`
}

type capabilityInfo struct {
	ID          string                      `json:"id"`
	Type        string                      `json:"type"`
	Description string                      `json:"description"`
	Params      map[string]json.RawMessage  `json:"params,omitempty"`
	Instances   json.RawMessage             `json:"instances,omitempty"`
	Error       string                      `json:"error,omitempty"`
	GrantedBy   string                      `json:"grantedBy,omitempty"`
	Commands    map[string]*hostcmd.Command `json:"commands,omitempty"`
	Title       string                      `json:"title,omitempty"`
	Consent     []hostcmd.ConsentItem       `json:"consent,omitempty"`
	Scope       []hostcmd.ScopeItem         `json:"scope,omitempty"`
}

type grant struct {
	ID         string          `json:"id"`
	Capability string          `json:"capability"`
	Params     json.RawMessage `json:"params"`
	Summary    string          `json:"summary"`
	Reason     string          `json:"reason,omitempty"`
	Lease      string          `json:"lease"`
	Expires    time.Time       `json:"expires,omitzero"`
	Socket     string          `json:"socket,omitempty"`
	Path       string          `json:"path,omitempty"`
	Source     string          `json:"source,omitempty"`
	Addresses  []string        `json:"addresses,omitempty"`
	Granted    time.Time       `json:"granted"`
	Holders    []mounts.Holder `json:"holders,omitempty"`
	mnt        *mounts.GrantMount

	cap    *capability
	conns  map[*spliced]bool // under broker.mu
	ended  chan struct{}
	end    func(why string)
	unlock func()
}

type pending struct {
	ID         string          `json:"id"`
	Capability string          `json:"capability"`
	Params     json.RawMessage `json:"params"`
	Summary    string          `json:"summary"`
	Reason     string          `json:"reason"`
	Lease      string          `json:"lease"`
	// Quoted as the notification says them: the heading of the window shows them as they are
	Bounds    string          `json:"bounds,omitempty"`
	Command   string          `json:"command,omitempty"`
	Arguments json.RawMessage `json:"arguments,omitempty"`
	Options   bool            `json:"options"`

	answer chan wire.Request
	seq    uint64
}

type logEntry struct {
	Time     time.Time `json:"time"`
	Summary  string    `json:"summary"`
	Reason   string    `json:"reason,omitempty"`
	Decision string    `json:"decision"`
}

type asker func(ctx context.Context, p notify.Prompt) (string, error)

type gate struct {
	asking       map[string]bool
	refused      int
	blockedUntil time.Time
}

type broker struct {
	cfg  config
	caps map[string]*capability
	sb   *sandbox
	ask  asker

	mu         sync.Mutex
	grants     map[string]*grant
	tickets    map[string]*ticket
	pending    map[string]*pending
	gates      map[string]*gate
	log        []logEntry
	standing   []*standingGrant
	shared     bool
	pendingSeq uint64
	shareAsked bool
	lockOK     bool
	locks      uint64
	watches    map[chan []byte]bool
	heldGrants []held
	// Held while a folder is attached and while the holders of an ended one are listed: the scan takes the mount table
	// of the sandbox for what it reaches anyway, so no mount may join it meanwhile
	attachMu sync.Mutex
	calls    []callRecord
	ports    map[string]*portState
	clock    clock
	// listeners: by address relative to the grant directory
	socketsMu sync.Mutex
	listeners map[string]*hostListener
}

func randomID() string {
	b := make([]byte, 8)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func hashOf(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:8])
}
