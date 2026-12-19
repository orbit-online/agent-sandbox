package spec

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"slices"
	"strconv"
	"strings"
)

const (
	ConfigMaxBytes = 64 << 10
	ConfigMaxNames = 64
	ConfigMaxRules = 64
)

// The members of an object in order, duplicates kept.
type jsonValue struct {
	tok     json.Token
	members []jsonMember
	items   []jsonValue
}

type jsonMember struct {
	key string
	val jsonValue
}

func readJSON(dec *json.Decoder) (jsonValue, error) {
	t, err := dec.Token()
	if err != nil {
		return jsonValue{}, err
	}
	v := jsonValue{tok: t}
	switch t {
	case json.Delim('{'):
		for dec.More() {
			k, err := dec.Token()
			if err != nil {
				return v, err
			}
			val, err := readJSON(dec)
			if err != nil {
				return v, err
			}
			v.members = append(v.members, jsonMember{k.(string), val})
		}
		_, err = dec.Token()
	case json.Delim('['):
		for dec.More() {
			item, err := readJSON(dec)
			if err != nil {
				return v, err
			}
			v.items = append(v.items, item)
		}
		_, err = dec.Token()
	}
	return v, err
}

type configRule struct {
	iface, member string
	hasPath       bool // A message without a path matches no rule with one
	path          string
	subtree       bool
}

type configName struct {
	policy     Level
	calls      []configRule
	broadcasts []configRule
	versions   map[string]uint32 // By IFACE@PATH
	ruled      bool              // Any call or broadcast rule or version
}

type Config struct {
	names map[string]*configName
}

// Written from docs/permissions.md (D-Bus): a tree of the JSON first, then checked, without the decoder of the
// proxy.
func ParseConfig(data []byte) (*Config, error) {
	if len(data) > ConfigMaxBytes {
		return nil, errors.New("too big")
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	top, err := readJSON(dec)
	if err != nil {
		return nil, err
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, errors.New("data after the object")
	}
	if top.tok != json.Delim('{') || len(top.members) > ConfigMaxNames || dupKeys(top) {
		return nil, errors.New("not an object of at most 64 distinct names")
	}
	c := &Config{names: map[string]*configName{}}
	for _, m := range top.members {
		if !WellKnownName(m.key) || m.key == DriverName || m.val.tok != json.Delim('{') || dupKeys(m.val) {
			return nil, fmt.Errorf("%q: not a name with an object of its own", m.key)
		}
		n := &configName{versions: map[string]uint32{}}
		for _, f := range m.val.members {
			switch f.key {
			case "policy":
				s, _ := f.val.tok.(string)
				n.policy = map[string]Level{"see": See, "talk": Talk, "own": Own}[s]
				if n.policy == None {
					return nil, fmt.Errorf("%q: policy %v", m.key, f.val.tok)
				}
			case "call", "broadcast":
				if f.val.tok != json.Delim('[') || len(f.val.items) > ConfigMaxRules {
					return nil, fmt.Errorf("%q: %s not a list of at most 64", m.key, f.key)
				}
				for _, item := range f.val.items {
					s, ok := item.tok.(string)
					r, valid := configRuleOf(s)
					if !ok || !valid {
						return nil, fmt.Errorf("%q: rule %v", m.key, item.tok)
					}
					n.ruled = true
					if f.key == "call" {
						n.calls = append(n.calls, r)
					} else {
						n.broadcasts = append(n.broadcasts, r)
					}
				}
			case "versions":
				if f.val.tok != json.Delim('{') || len(f.val.members) > ConfigMaxRules || dupKeys(f.val) {
					return nil, fmt.Errorf("%q: versions not an object of at most 64", m.key)
				}
				for _, v := range f.val.members {
					iface, path, ok := strings.Cut(v.key, "@")
					num, isNum := v.val.tok.(json.Number)
					u, err := strconv.ParseUint(string(num), 10, 32)
					if !ok || !Interface(iface) || !Path(path) || !isNum || err != nil {
						return nil, fmt.Errorf("%q: version %q %v", m.key, v.key, v.val.tok)
					}
					n.versions[v.key] = uint32(u)
					n.ruled = true
				}
			default:
				return nil, fmt.Errorf("%q: field %q", m.key, f.key)
			}
		}
		if n.policy == None && !n.ruled {
			return nil, fmt.Errorf("%q: nothing given", m.key)
		}
		c.names[m.key] = n
	}
	return c, nil
}

func dupKeys(v jsonValue) bool {
	seen := map[string]bool{}
	for _, m := range v.members {
		if seen[m.key] {
			return true
		}
		seen[m.key] = true
	}
	return false
}

func configRuleOf(s string) (configRule, bool) {
	var r configRule
	method, path, hasPath := strings.Cut(s, "@")
	if hasPath {
		r.hasPath = true
		switch {
		case path == "/*":
		case strings.HasSuffix(path, "/*"):
			r.path, r.subtree = strings.TrimSuffix(path, "/*"), true
			if r.path == "/" || !Path(r.path) {
				return r, false
			}
		case Path(path):
			r.path = path
		default:
			return r, false
		}
	}
	if method == "*" || method == "" && hasPath {
		return r, true
	}
	i := strings.LastIndex(method, ".")
	if i < 0 || !Interface(method[:i]) || method[i+1:] != "*" && !Member(method[i+1:]) {
		return r, false
	}
	r.iface = method[:i]
	if method[i+1:] != "*" {
		r.member = method[i+1:]
	}
	return r, true
}

func (c *Config) Names() []string {
	var out []string
	for n := range c.names {
		out = append(out, n)
	}
	slices.Sort(out)
	return out
}

// Any rule gives its name TALK, as in xdg-dbus-proxy.
func (c *Config) Level(name string) Level {
	if name == DriverName {
		return Talk
	}
	n := c.names[name]
	switch {
	case n == nil:
		return None
	case n.ruled:
		return max(n.policy, Talk)
	}
	return n.policy
}

func (c *Config) Calls(name, path, iface, member string) bool {
	if name == DriverName {
		return true
	}
	n := c.names[name]
	if n == nil {
		return false
	}
	return n.policy >= Talk || anyRule(n.calls, path, iface, member)
}

func (c *Config) Version(name, path, iface string) (uint32, bool) {
	n := c.names[name]
	if n == nil {
		return 0, false
	}
	v, ok := n.versions[iface+"@"+path]
	return v, ok
}

func (c *Config) Versioned() (names, paths, ifaces []string) {
	for name, n := range c.names {
		for key := range n.versions {
			iface, path, _ := strings.Cut(key, "@")
			names, paths, ifaces = append(names, name), append(paths, path), append(ifaces, iface)
		}
	}
	for _, l := range [][]string{names, paths, ifaces} {
		slices.Sort(l)
	}
	return names, paths, ifaces
}

func anyRule(rs []configRule, path, iface, member string) bool {
	for _, r := range rs {
		pathOK := !(r.hasPath && path == "") && !r.subtree && (r.path == "" || path == r.path) ||
			r.subtree && (path == r.path || strings.HasPrefix(path, r.path+"/"))
		if pathOK && (r.iface == "" || r.iface == iface) && (r.member == "" || r.member == member) {
			return true
		}
	}
	return false
}

// TALK from a rule doesn't count here: a call rule passes no broadcast, as in xdg-dbus-proxy 0.1.9.
func (c *Config) Broadcasts(name, path, iface, member string) bool {
	if name == DriverName {
		return true
	}
	n := c.names[name]
	return n != nil && (n.policy >= Talk || anyRule(n.broadcasts, path, iface, member))
}
