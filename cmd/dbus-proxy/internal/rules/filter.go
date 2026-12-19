// Package rules reads the config of the proxy and matches messages against it as xdg-dbus-proxy does.
package rules

import "strings"

// The policy levels of xdg-dbus-proxy, each implying the ones before it.
type Policy int

const (
	None Policy = iota
	See
	Talk
	Own
)

// A version filter applies to neither calls nor broadcasts: the proxy answers in place of the owner.
type Kind uint8

const (
	Call Kind = 1 << iota
	Broadcast
	Version
	All = Call | Broadcast
)

type Filter struct {
	policy      Policy
	types       Kind
	hasPath     bool
	path        string
	pathSubtree bool // "@/*" leaves path empty and covers every path
	iface       string
	member      string
	version     uint32
}

var matchAll = map[Policy]*Filter{
	See:  {policy: See, types: All},
	Talk: {policy: Talk, types: All},
	Own:  {policy: Own, types: All},
}

// As filter_matches of xdg-dbus-proxy.
func (f *Filter) Matches(t Kind, path, iface, member string) bool {
	if f.policy < Talk || f.types&t == 0 {
		return false
	}
	if f.hasPath {
		if path == "" {
			return false
		}
		if f.pathSubtree {
			if !strings.HasPrefix(path, f.path) || (len(path) > len(f.path) && path[len(f.path)] != '/') {
				return false
			}
		} else if path != f.path {
			return false
		}
	}
	if f.iface != "" && f.iface != iface {
		return false
	}
	if f.member != "" && f.member != member {
		return false
	}
	return true
}

func AnyMatches(fs []*Filter, t Kind, path, iface, member string) bool {
	for _, f := range fs {
		if f.Matches(t, path, iface, member) {
			return true
		}
	}
	return false
}

func VersionOf(fs []*Filter, path, iface string) (uint32, bool) {
	for _, f := range fs {
		if f.types == Version && f.path == path && f.iface == iface {
			return f.version, true
		}
	}
	return 0, false
}

// MatchAll is the filter a unique name gets from its own policy, as match_all of xdg-dbus-proxy.
func MatchAll(p Policy) *Filter { return matchAll[p] }

// A policy of TALK or OWN passes every broadcast, a broadcast rule those it matches, a call rule none, as in
// xdg-dbus-proxy 0.1.9.
func BroadcastPasses(fs []*Filter, path, iface, member string) bool {
	return AnyMatches(fs, Broadcast, path, iface, member)
}
