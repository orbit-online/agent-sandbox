package main

import (
	"log/slog"
	"math"
	"slices"
	"strings"
	"sync"
	"time"
)

// Logged as `Step step=<name>` by the helpers on the host, as `Listening` by dbus-proxy, prepared and ready by
// supervise
const (
	stepPrepared = "prepared"
	stepProxy    = "proxy"
	stepSandbox  = "sandbox"
	stepNetwork  = "network"
	stepReady    = "ready"
)

// Each text shows from its marker on
var steps = []struct{ name, text string }{
	{"", "Preparing the sandbox"},
	{stepPrepared, "Starting the D-Bus proxy"},
	{stepProxy, "Creating the sandbox"},
	{stepSandbox, "Connecting the sandbox to the network"},
	{stepNetwork, "Starting <app>"},
	{stepReady, ""},
}

func stepText(app string, i int) string {
	return strings.Replace(steps[i].text, "<app>", app, 1)
}

// By the start of the entry alone, the level and message of the helper: what the sandbox gets into the line of a
// helper, the member of a refused call say, comes after, quoted
func marker(cfg *config, e entry) string {
	switch e.ident {
	case progName(cfg):
		if name, ok := strings.CutPrefix(e.msg, "level=INFO msg=Step step="); ok {
			return name
		}
	case "dbus-proxy":
		if strings.HasPrefix(e.msg, "level=INFO msg=Listening ") {
			return stepProxy
		}
	}
	return ""
}

// Each step at its median share of the time of earlier launches, the bar creeping towards the next step and never
// past it. The copy of the store, which only a rebuild brings, gets a segment of its own
type progress struct {
	sp  *splash
	app string

	mu     sync.Mutex
	began  time.Time
	paused time.Duration // Copying the store
	pause  time.Time     // When the copy started, zero when not copying
	cur    int
	at     map[string]time.Duration
	shown  float64 // The bar never goes back
	// From earlier launches: the median duration to each step, and the share of the whole start that makes
	median map[string]time.Duration
	share  map[string]float64
	// The bar when the copy started, and where its segment ended, which the rest of the start is scaled into
	copyFrom, copyTo float64
}

func newProgress(sp *splash, began time.Time, hist []map[string]time.Duration) *progress {
	p := &progress{sp: sp, began: began, at: map[string]time.Duration{"": 0}, median: map[string]time.Duration{"": 0}}
	for _, s := range steps[1:] {
		var ds []time.Duration
		for _, h := range hist {
			if d, ok := h[s.name]; ok {
				ds = append(ds, d)
			}
		}
		if len(ds) > 0 {
			slices.Sort(ds)
			p.median[s.name] = ds[len(ds)/2]
		}
	}
	if total := p.median[stepReady]; total > 0 {
		p.share = map[string]float64{"": 0}
		last := 0.0
		for _, s := range steps[1:] {
			if d, ok := p.median[s.name]; ok {
				last = min(max(last, float64(d)/float64(total)), 1)
				p.share[s.name] = last
			}
		}
	}
	p.mu.Lock()
	p.send(true)
	p.mu.Unlock()
	return p
}

// Without the time of the copy. Under mu
func (p *progress) elapsed(now time.Time) time.Duration {
	e := now.Sub(p.began) - p.paused
	if !p.pause.IsZero() {
		e -= now.Sub(p.pause)
	}
	return e
}

// A marker that comes late, after the ready line of the app say, still counts for the durations
func (p *progress) mark(name string, at time.Time) {
	i := slices.IndexFunc(steps, func(s struct{ name, text string }) bool { return s.name == name })
	p.mu.Lock()
	defer p.mu.Unlock()
	if _, ok := p.at[name]; i < 0 || ok {
		return
	}
	p.at[name] = p.elapsed(at)
	if i > p.cur && p.cur != len(steps)-1 {
		p.cur = i
		if name != stepReady {
			p.send(true)
		}
	}
}

// A copy runs from a few paths to the whole closure, so no history tells how long it takes: the bar goes by its time
// so far over that time extrapolated from f plus the rest of the start, which only grows and ends where the rest of
// the start takes over
func (p *progress) copying(f float64) { p.storeStep("Copying the sandbox programs", f) }

// A store that can't be kept goes before its copy, in the same segment
func (p *progress) removing() { p.storeStep("Removing the old Nix store", 0) }

func (p *progress) storeStep(text string, f float64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	now := time.Now()
	if p.pause.IsZero() {
		p.pause = now
		p.copyFrom = p.shown
	}
	g := f
	if p.share != nil {
		g = p.copyFrom + (1-p.copyFrom)*p.copyShare(f, now)
	}
	p.shown = max(p.shown, g)
	p.sp.step(text, &p.shown)
}

// copyShare is the share of the copy in what the start had left when the copy began, with f of it done. Under mu
func (p *progress) copyShare(f float64, now time.Time) float64 {
	c := float64(now.Sub(p.pause))
	rest := (1 - p.copyFrom) * float64(p.median[stepReady])
	if c*f == 0 {
		return 0
	}
	// c / (c/f + rest), c/f being the whole copy
	return c * f / (c + rest*f)
}

func (p *progress) copied() {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.pause.IsZero() {
		return
	}
	now := time.Now()
	if p.share != nil {
		p.copyTo = p.copyFrom + (1-p.copyFrom)*p.copyShare(1, now)
	}
	p.paused += now.Sub(p.pause)
	p.pause = time.Time{}
	p.send(true)
}

func (p *progress) tick() {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.pause.IsZero() {
		p.send(false)
	}
}

// Under mu
func (p *progress) send(text bool) {
	st := splashState{}
	if text {
		st.Text = stepText(p.app, p.cur)
	}
	if f, ok := p.estimate(p.elapsed(time.Now())); ok {
		if p.copyTo > 0 {
			// After a copy: the rest of the start in what the copy left
			f = p.copyTo + max(f-p.copyFrom, 0)/(1-p.copyFrom)*(1-p.copyTo)
		}
		p.shown = max(p.shown, f)
		st.Progress = &p.shown
	} else if !text {
		return
	}
	p.sp.send(st)
}

// estimate is the share of the start done after elapsed: from the latest step reached with a share towards the next
// step with one, over the median time between them. Under mu
func (p *progress) estimate(elapsed time.Duration) (float64, bool) {
	if p.share == nil {
		return 0, false
	}
	// The latest step reached, this time and in earlier launches
	from := ""
	for _, s := range steps[1 : p.cur+1] {
		_, had := p.share[s.name]
		if _, ok := p.at[s.name]; ok && had {
			from = s.name
		}
	}
	to := stepReady
	for _, s := range steps[p.cur+1:] {
		if _, ok := p.share[s.name]; ok {
			to = s.name
			break
		}
	}
	if from == stepReady {
		return 1, true
	}
	d := max(p.median[to]-p.median[from], 100*time.Millisecond)
	x := float64(elapsed-p.at[from]) / float64(d)
	return min(p.share[from]+(p.share[to]-p.share[from])*creep(x), 0.99), true
}

// creep is x up to 0.8, then nears 1 without reaching it, as smoothly
func creep(x float64) float64 {
	if x <= 0.8 {
		return max(x, 0)
	}
	return 0.8 + 0.2*(1-math.Exp(-(x-0.8)/0.2))
}

// Later launches estimate from this line
func (p *progress) started() {
	p.mu.Lock()
	defer p.mu.Unlock()
	var attrs []any
	for _, s := range steps[1:] {
		if d, ok := p.at[s.name]; ok {
			attrs = append(attrs, s.name, d.Round(time.Millisecond))
		}
	}
	if p.paused > 0 {
		attrs = append(attrs, "copy", p.paused.Round(time.Millisecond))
	}
	slog.Info("Started", attrs...)
}

func parseStarted(msg string) map[string]time.Duration {
	rest, ok := strings.CutPrefix(msg, "level=INFO msg=Started")
	if !ok || (rest != "" && rest[0] != ' ') {
		return nil
	}
	d := map[string]time.Duration{}
	for _, kv := range strings.Fields(rest) {
		k, v, _ := strings.Cut(kv, "=")
		if t, err := time.ParseDuration(v); err == nil {
			d[k] = t
		}
	}
	return d
}
