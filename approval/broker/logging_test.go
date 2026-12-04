package broker

// Regression tests for the 2026-12-04 review of the broker's log and recent
// events: each failed before its fix.

import (
	"context"
	"fmt"
	"io"
	"net"
	"regexp"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// lengthHID types slowly, so a longer secret takes longer, and fails the
// failAt-th Type call with an error that counts strokes, as the firmware's
// once did.
type lengthHID struct {
	fakeHID
	delay  time.Duration
	calls  atomic.Int64
	failAt atomic.Int64 // 0: none
}

func (h *lengthHID) Type(ctx context.Context, s []wire.Stroke) error {
	n := h.calls.Add(1)
	if n == h.failAt.Load() {
		return fmt.Errorf("stroke %d of %d: the USB went away", n, n+3)
	}
	select {
	case <-time.After(h.delay):
	case <-ctx.Done():
		return ctx.Err()
	}
	return h.fakeHID.Type(ctx, s)
}

var (
	// What a timeline may differ in apart from ids: the times of steps that
	// aren't a secret's, of the ask and of the request's end.
	stepTimes  = regexp.MustCompile(`(in |after=|total=|after-decision=)\d+ms`)
	askExpires = regexp.MustCompile(`expires=\d+s`)
	secretStep = regexp.MustCompile(` seq=\d+ (secret|erase) `)
)

func normalize(text, id string) string {
	text = strings.ReplaceAll(text, id, "ID")
	if secretStep.MatchString(text) {
		return text // its time, if it had one, must not differ
	}
	return askExpires.ReplaceAllString(stepTimes.ReplaceAllString(text, "${1}Nms"), "expires=Ns")
}

// Fix 1: a secret of 3 characters and one of 17 leave the same lines in the
// log and the same recent events, typed in full or in part, and the daemon
// gets the same error text: no count, no time.
func TestSecretLengthLeavesNoTrace(t *testing.T) {
	h := newHarness(t)
	hid := &lengthHID{delay: 5 * time.Millisecond}
	h.b.cfg.HID = hid
	mac := h.connectApprover(h.mac)
	mac.next("roster")
	d, _ := h.connectDaemon(h.target)

	// run approves an ask with secret and steps through it; partial fails
	// the secret at its last character but one, and the erase after it.
	run := func(secret string, partial bool) (id string, typed float64, errs []string) {
		t.Helper()
		id, _ = d.ask(h.target, wire.KindSecurityAgent, wire.SecretMac, false)
		reqEnv := envFrom(t, d.read()["request"])
		mac.next("request")
		h.log.wait("req "+id, "no-screen")
		mac.decide(reqEnv, wire.Approve, h.mac.presence, secret)
		if m := d.read(); m["op"] != "decision" {
			t.Fatalf("daemon got %v", m)
		}
		keyMap := &wire.KeyMap{Map: map[string][]wire.Stroke{"a": {{0x04, 0}}}}
		hid.calls.Store(0)
		hid.failAt.Store(0)
		if partial {
			hid.failAt.Store(int64(len(secret) - 1))
		}
		seq := 0
		step := func(s wire.Step) map[string]any {
			seq++
			d.send(map[string]any{"op": "step", "id": id, "seq": seq, "step": s})
			r := d.read()
			if r["op"] != "stepped" || r["ok"] != (!partial || s.Click != nil) {
				t.Fatalf("step %d: %v", seq, r)
			}
			if e, ok := r["error"].(string); ok {
				errs = append(errs, e)
			}
			return r
		}
		step(wire.Step{Click: &wire.Point{X: 0.5, Y: 0.5}})
		typed, _ = step(wire.Step{Secret: keyMap})["typed"].(float64)
		if !partial {
			step(wire.Step{Keys: []wire.Stroke{{0x28, 0}}})
		}
		hid.calls.Store(0)
		if partial {
			hid.failAt.Store(1)
		}
		step(wire.Step{Erase: int(typed)})
		d.send(map[string]any{"op": "done", "id": id, "ok": !partial})
		h.log.wait("approvals: req "+id, " finished ")
		return id, typed, errs
	}
	timeline := func(id string) (lines, events []string) {
		for _, line := range h.log.find("approvals: req " + id) {
			lines = append(lines, normalize(line, id))
		}
		for _, e := range h.b.State().Recent {
			if e.ID != id {
				continue
			}
			e.At = 0
			if !secretStep.MatchString(e.Detail) {
				e.Ms = 0
			}
			events = append(events, normalize(string(mustJSON(e)), id))
		}
		return lines, events
	}
	for _, partial := range []bool{false, true} {
		short, typedShort, errsShort := run("aaa", partial)
		long, typedLong, errsLong := run(strings.Repeat("a", 17), partial)
		// The daemon still learns how many characters to erase.
		if want := map[bool][2]float64{false: {3, 17}, true: {1, 15}}[partial]; typedShort != want[0] || typedLong != want[1] {
			t.Errorf("partial=%t: typed %v and %v, want %v", partial, typedShort, typedLong, want)
		}
		if strings.Join(errsShort, "|") != strings.Join(errsLong, "|") || strings.ContainsAny(strings.Join(errsShort, ""), "0123456789") {
			t.Errorf("partial=%t: errors to the daemon %q and %q", partial, errsShort, errsLong)
		}
		linesShort, eventsShort := timeline(short)
		linesLong, eventsLong := timeline(long)
		if strings.Join(linesShort, "\n") != strings.Join(linesLong, "\n") {
			t.Errorf("partial=%t: the log differs by the secret's length:\n%s\n---\n%s", partial,
				strings.Join(linesShort, "\n"), strings.Join(linesLong, "\n"))
		}
		if strings.Join(eventsShort, "\n") != strings.Join(eventsLong, "\n") {
			t.Errorf("partial=%t: the recent events differ by the secret's length:\n%s\n---\n%s", partial,
				strings.Join(eventsShort, "\n"), strings.Join(eventsLong, "\n"))
		}
		want := []string{" secret ok", " erase ok"}
		if partial {
			want = []string{` secret partial error="the keyboard failed while typing"`, ` erase failed error="the keyboard failed while typing"`}
		}
		for _, w := range want {
			if !strings.Contains(strings.Join(linesShort, "\n"), w) {
				t.Errorf("partial=%t: no line with %q in:\n%s", partial, w, strings.Join(linesShort, "\n"))
			}
		}
	}
}

// Fix 2: what peers who haven't authenticated make the broker log is one
// line per reason per window, then how many it left out.
func TestUnauthenticatedLinesAreRateLimited(t *testing.T) {
	h := newHarness(t)
	const n = 30
	// closed waits until the broker has closed a connection: it's done
	// with what was sent on it.
	closed := func(c *chanConn) {
		t.Helper()
		ctx, cancel := context.WithTimeout(h.ctx, 5*time.Second)
		defer cancel()
		for {
			if _, err := c.Read(ctx); err != nil {
				if err != io.EOF {
					t.Fatalf("connection not closed: %v", err)
				}
				return
			}
		}
	}
	stranger := newParty(t)
	refuseOne := func() { closed(h.connectApprover(stranger).conn) }
	for i := 0; i < n; i++ {
		refuseOne()
		// A new device's box while no pairing is open.
		mine, theirs := connPair()
		go h.b.ServeApprover(h.ctx, theirs)
		_, _ = mine.Read(h.ctx) // hello
		_ = mine.Write(h.ctx, mustJSON(map[string]any{"op": "box", "box": wire.Bytes(make([]byte, 100))}))
		closed(mine)
	}
	mac := h.connectApprover(h.mac)
	mac.next("roster")
	for i := 0; i < n; i++ {
		_ = mac.conn.Write(h.ctx, mustJSON(map[string]any{"op": "box", "box": wire.Bytes(make([]byte, 200))}))
	}
	_ = mac.conn.Write(h.ctx, mustJSON(map[string]any{"op": "ping"}))
	for string(mac.raw()) != `{"op":"pong"}` { // the boxes were handled before it
	}
	reasons := []struct{ line, reason string }{
		{"approver auth refused: ", "approver auth refused"},
		{"box from a new device dropped: no pairing is open", "box from a new device without a pairing"},
		{"box from " + h.mac.id + " dropped: it doesn't open", "box that doesn't open"},
	}
	for _, r := range reasons {
		if got := h.log.find(r.line); len(got) != 1 {
			t.Errorf("%q logged %d times", r.line, len(got))
		}
	}
	// Once the window has passed: how many it left out, and the next one.
	h.offset.Add(int64(quietWindow + time.Second))
	for _, r := range reasons {
		h.log.wait(fmt.Sprintf("approvals: not logged: %d more of %q within 10s", n-1, r.reason))
	}
	refuseOne()
	if got := h.log.find(reasons[0].line); len(got) != 2 {
		t.Errorf("after the window: %q logged %d times", reasons[0].line, len(got))
	}
}

// Fix 3: an ask from a clock that is a minute or more behind is "skew",
// though by the JetKVM's clock it has expired too.
func TestSlowTargetClockIsSkewNotExpired(t *testing.T) {
	h := newHarness(t)
	d, _ := h.connectDaemon(h.target)
	for _, c := range []struct{ behind, lifetime int64 }{{70, 60}, {130, 120}} {
		id, _ := d.askWith(h.target, h.target.ID(), wire.KindSudo, func(a *wire.Ask) {
			a.Issued -= c.behind
			a.Expires = a.Issued + c.lifetime
		})
		if m := d.read(); m["op"] != "rejected" || m["id"] != id || m["code"] != "skew" ||
			!strings.Contains(m["reason"].(string), fmt.Sprintf("%d s behind", c.behind)) {
			t.Errorf("%d s behind, asks of %d s: %v", c.behind, c.lifetime, m)
		}
	}
	// With the clocks together, an expired ask is still "expired".
	id, _ := d.askWith(h.target, h.target.ID(), wire.KindSudo, func(a *wire.Ask) { a.Issued -= 50; a.Expires = a.Issued + 40 })
	if m := d.read(); m["op"] != "rejected" || m["id"] != id || m["code"] != "expired" {
		t.Errorf("expired ask: %v", m)
	}
}

// quietBroker is a broker without a roster or a Run loop, with logf.
func quietBroker(t testing.TB, logf func(string, ...any)) *Broker {
	b, err := New(Config{Store: &memStore{files: map[string][]byte{}}, HID: &fakeHID{}, Logf: logf})
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// Fix 4: while the device's log is slow to write a line, State waits for
// the timeline without holding the broker's lock.
func TestStateDoesntHoldTheBrokerWhileTheLogWrites(t *testing.T) {
	var slow atomic.Bool
	writing, release := make(chan struct{}), make(chan struct{})
	b := quietBroker(t, func(string, ...any) {
		if slow.Load() {
			close(writing)
			<-release
		}
	})
	slow.Store(true)
	go b.trace(Event{ID: "x", Step: "step", Detail: "slow"})
	<-writing
	slow.Store(false)
	state := make(chan State)
	go func() { state <- b.State() }()
	time.Sleep(100 * time.Millisecond) // State waits for the timeline now
	free := make(chan bool)
	go func() { free <- b.Enabled() }() // takes b.mu
	select {
	case <-free:
	case <-time.After(2 * time.Second):
		close(release)
		t.Fatal("the broker's lock waited for the log")
	}
	close(release)
	if s := <-state; len(s.Recent) != 1 || s.Recent[0].Detail != "slow" {
		t.Fatalf("state %+v", s)
	}
}

// Fix 5: once the timeline is full, a line replaces the oldest in place
// instead of copying all 200 (about 25 KB a line before).
func TestTraceDoesntCopyTheTimeline(t *testing.T) {
	b := quietBroker(t, func(string, ...any) {})
	e := Event{ID: "0123456789abcdef0123456789abcdef", Kind: wire.KindSudo, State: "pending", Step: "step", Detail: "seq=1 click"}
	for i := 0; i < auditSize; i++ {
		b.trace(e)
	}
	const n = 1000
	var before, after runtime.MemStats
	runtime.GC()
	runtime.ReadMemStats(&before)
	for i := 0; i < n; i++ {
		b.trace(e)
	}
	runtime.ReadMemStats(&after)
	if per := (after.TotalAlloc - before.TotalAlloc) / n; per > 2048 {
		t.Fatalf("%d bytes per line", per)
	}
}

func BenchmarkTraceFullTimeline(bm *testing.B) {
	b := quietBroker(bm, func(string, ...any) {})
	e := Event{ID: "0123456789abcdef0123456789abcdef", Kind: wire.KindSudo, State: "pending", Step: "step", Detail: "seq=1 click"}
	for i := 0; i < auditSize; i++ {
		b.trace(e)
	}
	bm.ReportAllocs()
	bm.ResetTimer()
	for i := 0; i < bm.N; i++ {
		b.trace(e)
	}
}

// Fix 6: when an approver was last heard keeps the monotonic clock, so a
// wall clock that steps back can't make a dead socket look fresh.
func TestLastHeardKeepsTheMonotonicClock(t *testing.T) {
	h := newHarness(t)
	mac := h.connectApprover(h.mac)
	mac.next("roster")
	h.b.mu.Lock()
	var heard []time.Time
	for c := range h.b.direct[h.mac.id] {
		heard = append(heard, c.lastHeard())
	}
	h.b.mu.Unlock()
	if len(heard) != 1 || !strings.Contains(heard[0].String(), " m=") {
		t.Fatalf("last heard %v: no monotonic reading", heard)
	}
	var a approverConn
	stamp := time.Now()
	a.markHeard(stamp)
	if got := a.lastHeard(); got != stamp {
		t.Fatalf("last heard %v, stamped %v", got, stamp)
	}
}

// Fix 7: the decision's line says whether the target's link took it.
func TestDecidedLineSaysWhetherTheLinkTookIt(t *testing.T) {
	h := newHarness(t)
	mac := h.connectApprover(h.mac)
	mac.next("roster")
	d, _ := h.connectDaemon(h.target)
	id, _ := d.ask(h.target, wire.KindSudo, wire.SecretNone, false)
	reqEnv := envFrom(t, d.read()["request"])
	mac.next("request")
	// The target's link is gone, and the broker hasn't noticed yet.
	x, y := net.Pipe()
	defer y.Close()
	dead := &linkConn{rw: x, target: h.target.ID(), out: make(chan []byte), done: make(chan struct{}), logf: h.log.Logf}
	dead.close()
	h.b.mu.Lock()
	h.b.link = dead
	h.b.mu.Unlock()
	mac.decide(reqEnv, wire.Approve, h.mac.presence, "")
	h.log.wait("approvals: req "+id+" decided ", "target=lost")
	if got := h.log.find("approvals: req "+id+" decided ", "target=told"); len(got) != 0 {
		t.Errorf("told the target: %q", got)
	}
	h.log.wait("approvals: req "+id+" finished state=failed", "the target isn't connected")
}
