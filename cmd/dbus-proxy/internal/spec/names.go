// Package spec is a model of the D-Bus specification (https://dbus.freedesktop.org/doc/dbus-specification.html,
// "Message Protocol"), written from it alone, with the documented rules of the proxy on top. Tests hold the parsers
// of the proxy and of godbus against it. Where the specification is silent, a comment names whose behaviour is taken.
package spec

import "strings"

// "Valid Names"
const MaxNameLength = 255

func nameChar(c byte, hyphen bool) bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || hyphen && c == '-'
}

func dotted(s string, hyphen, digitFirst bool) bool {
	elems := strings.Split(s, ".")
	if len(elems) < 2 {
		return false
	}
	for _, e := range elems {
		if e == "" || !digitFirst && e[0] >= '0' && e[0] <= '9' {
			return false
		}
		for i := 0; i < len(e); i++ {
			if !nameChar(e[i], hyphen) {
				return false
			}
		}
	}
	return true
}

func UniqueName(s string) bool {
	return len(s) <= MaxNameLength && strings.HasPrefix(s, ":") && dotted(s[1:], true, true)
}

func WellKnownName(s string) bool {
	return len(s) <= MaxNameLength && dotted(s, true, false)
}

func BusName(s string) bool { return UniqueName(s) || WellKnownName(s) }

func Interface(s string) bool { return len(s) <= MaxNameLength && dotted(s, false, false) }

func ErrorName(s string) bool { return Interface(s) }

func Member(s string) bool {
	if s == "" || len(s) > MaxNameLength || s[0] >= '0' && s[0] <= '9' {
		return false
	}
	for i := 0; i < len(s); i++ {
		if !nameChar(s[i], false) {
			return false
		}
	}
	return true
}

func Path(s string) bool {
	if s == "/" {
		return true
	}
	if !strings.HasPrefix(s, "/") {
		return false
	}
	for _, e := range strings.Split(s[1:], "/") {
		if e == "" {
			return false
		}
		for i := 0; i < len(e); i++ {
			if !nameChar(e[i], false) {
				return false
			}
		}
	}
	return true
}

// dbus-daemon disconnects a client that uses them.
const (
	LocalPath      = "/org/freedesktop/DBus/Local"
	LocalInterface = "org.freedesktop.DBus.Local"
)
