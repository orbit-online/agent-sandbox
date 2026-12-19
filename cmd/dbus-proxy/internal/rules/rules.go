package rules

const BusName = "org.freedesktop.DBus"

// Never changed once in use.
type Rules struct {
	sets []*Set
}

func New(sets ...*Set) *Rules {
	bus := newSet()
	bus.byName[BusName] = []*Filter{{policy: Talk, types: All}}
	return &Rules{sets: append([]*Set{bus}, sets...)}
}

func (r *Rules) Lookup(name string) (Policy, []*Filter) {
	p := None
	var matched []*Filter
	for _, rs := range r.sets {
		for _, f := range rs.byName[name] {
			p = max(p, f.policy)
			matched = append(matched, f)
		}
	}
	return p, matched
}

func (r *Rules) Names() []string {
	var out []string
	for _, rs := range r.sets {
		for _, name := range rs.Names() {
			if name != BusName {
				out = append(out, name)
			}
		}
	}
	return out
}
