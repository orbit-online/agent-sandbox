package wire

import (
	"errors"
	"strings"

	"github.com/godbus/dbus/v5"
)

const (
	localPath      = "/org/freedesktop/DBus/Local"
	localInterface = "org.freedesktop.DBus.Local"
)

func validBusName(s string) bool {
	if len(s) > 255 {
		return false
	}
	unique := strings.HasPrefix(s, ":")
	elems := strings.Split(strings.TrimPrefix(s, ":"), ".")
	if len(elems) < 2 {
		return false
	}
	for _, e := range elems {
		if e == "" || !unique && e[0] >= '0' && e[0] <= '9' {
			return false
		}
		for i := 0; i < len(e); i++ {
			c := e[i]
			if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-') {
				return false
			}
		}
	}
	return true
}

// IsValid of godbus checks none of these. dbus-daemon disconnects a client that uses the local path or interface.
func checkNames(h map[dbus.HeaderField]dbus.Variant) error {
	for _, f := range []dbus.HeaderField{dbus.FieldDestination, dbus.FieldSender} {
		if v, ok := h[f]; ok && !validBusName(v.Value().(string)) {
			return errors.New("Invalid bus name")
		}
	}
	if v, ok := h[dbus.FieldSignature]; ok && !fullSignature(v.Value().(dbus.Signature).String()) {
		return errors.New("Invalid signature")
	}
	if v, ok := h[dbus.FieldPath]; ok && string(v.Value().(dbus.ObjectPath)) == localPath {
		return errors.New("The reserved local path")
	}
	if v, ok := h[dbus.FieldInterface]; ok && v.Value().(string) == localInterface {
		return errors.New("The reserved local interface")
	}
	return nil
}

// ParseSignature of godbus takes "()" and dict keys that are not basic types; the specification refuses both.
func fullSignature(s string) bool {
	for i := 0; i+1 < len(s); i++ {
		if s[i] == '(' && s[i+1] == ')' {
			return false
		}
		if s[i] == '{' && !strings.ContainsRune("ybnqiuxtdhsog", rune(s[i+1])) {
			return false
		}
	}
	return true
}
