package broker

// A request's timeline in the log and the recent events, and a log line for
// everything the broker refuses or drops: each test failed before its change.

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// steps returns the recent events' steps for one request, in order.
func (h *harness) steps(id string) []string {
	var steps []string
	for _, e := range h.b.State().Recent {
		if e.ID == id {
			steps = append(steps, e.Step)
		}
	}
	return steps
}

// waitSteps waits until the request's timeline is want.
func (h *harness) waitSteps(id string, want ...string) {
	h.t.Helper()
	var got []string
	for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline); time.Sleep(5 * time.Millisecond) {
		if got = h.steps(id); strings.Join(got, " ") == strings.Join(want, " ") {
			return
		}
	}
	h.t.Fatalf("timeline of %s:\n got %v\nwant %v", id, got, want)
}

func TestTimelineOfASudoRequest(t *testing.T) {
	h := newHarness(t)
	picture := []byte("\xff\xd8 a picture of the screen \xff\xd9")
	h.b.cfg.Screen = func(context.Context) ([]byte, error) { return picture, nil }
	mac := h.connectApprover(h.mac)
	mac.next("roster")
	d, err := h.connectDaemon(h.target)
	if err != nil {
		t.Fatal(err)
	}
	id, _ := d.ask(h.target, wire.KindSudo, wire.SecretNone, true)
	reqEnv := envFrom(t, d.read()["request"])
	mac.next("request")
	mac.next("screen")
	h.log.wait("req "+id, " screen ")
	mac.decideWith(reqEnv, func(dec *wire.Decision) { dec.Grant = wire.MaxGrant }, h.mac.presence, "")
	if m := d.read(); m["op"] != "decision" {
		t.Fatalf("daemon got %v", m)
	}
	h.waitSteps(id, "ask", "offered", "screen", "decided", "finished")
	for _, want := range [][]string{
		{" ask ", "kind=sudo", "target=" + h.target.ID(), "secret=none", "expires="},
		// The Mac is connected; the iPhone has no socket and there is no relay.
		{" offered ", "approvers=2 direct=1 relay=0 none=1", " in "},
		{" screen ", "bytes=", " in ", "approvers=2 direct=1"},
		{" decided ", "decision=approve", "by=" + h.mac.id, `name="Mac"`, "grant=10", "after=", "target=told"},
		{" finished ", "state=done", "total=", "after-decision="},
	} {
		line := h.log.wait(append([]string{"approvals: req " + id}, want...)...)
		if strings.Contains(line, "test sudo") {
			t.Errorf("the title (a command line) is in the log: %s", line)
		}
	}
	// The recent events are the same lines; the title only on the first.
	for _, e := range h.b.State().Recent {
		if e.ID != id {
			continue
		}
		if e.Kind != wire.KindSudo || e.Detail == "" || (e.Title != "") != (e.Step == "ask") {
			t.Errorf("event %+v", e)
		}
		if e.Step == "finished" && (e.State != "done" || e.By != h.mac.id) {
			t.Errorf("finished event %+v", e)
		}
	}
}

func TestTimelineOfATypedRequestHoldsNoSecret(t *testing.T) {
	const secret = "Zx9!hunter"
	h := newHarness(t)
	mac := h.connectApprover(h.mac)
	mac.next("roster")
	d, _ := h.connectDaemon(h.target)
	id, _ := d.ask(h.target, wire.KindOnePassword, wire.SecretOnePassword, false)
	reqEnv := envFrom(t, d.read()["request"])
	mac.next("request")
	h.log.wait("req "+id, "no-screen") // a person takes longer than the screen
	mac.decide(reqEnv, wire.Approve, h.mac.presence, secret)
	if m := d.read(); m["op"] != "decision" {
		t.Fatalf("daemon got %v", m)
	}
	keyMap := &wire.KeyMap{Map: map[string][]wire.Stroke{}}
	for i, c := range secret {
		keyMap.Map[string(c)] = []wire.Stroke{{byte(0x04 + i), 0x02}}
	}
	for seq, step := range []wire.Step{
		{Click: &wire.Point{X: 0.7012, Y: 0.554}},
		{Keys: []wire.Stroke{{0x04, 0}}}, // a letter: refused
		{Secret: keyMap},
		{Keys: []wire.Stroke{{0x28, 0}}},
		{Erase: 2},
	} {
		d.send(map[string]any{"op": "step", "id": id, "seq": seq + 1, "step": step})
		if r := d.read(); r["op"] != "stepped" || r["ok"] != (seq != 1) {
			t.Fatalf("step %d: %v", seq+1, r)
		}
	}
	d.send(map[string]any{"op": "done", "id": id, "ok": false, "note": "the prompt\nstayed"})
	h.waitSteps(id, "ask", "offered", "no-screen", "decided", "step", "step", "step", "step", "step", "finished")
	for _, step := range []string{" step seq=3 secret ", " step seq=5 erase "} {
		if line := h.log.wait("approvals: req "+id, step); !strings.HasSuffix(line, " ok") {
			t.Errorf("a secret's step says more than ok: %s", line)
		}
	}
	for _, want := range [][]string{
		{" decided ", "decision=approve", "secret=true", "target=told"},
		{" step seq=1 click x=0.7012 y=0.5540 ok in "},
		{" step seq=2 keys n=1 failed error="},
		// A secret or erase step has no count and no time: either tells the
		// secret's length.
		{" step seq=3 secret ok"},
		{" step seq=4 keys n=1 ok in "},
		{" step seq=5 erase ok"},
		// The daemon's note is quoted: it can't start a line of its own.
		{" finished state=failed ", `note="the prompt\nstayed"`, "total=", "after-decision="},
	} {
		h.log.wait(append([]string{"approvals: req " + id}, want...)...)
	}
	// Nothing of the secret or of a key: not in the log, not in the events.
	events := string(mustJSON(h.b.State().Recent))
	for _, text := range append(h.log.find(), events) {
		for _, banned := range []string{secret, secret[:4], "0x", "[40,", "[[", wire.B64.EncodeToString([]byte(secret))} {
			if strings.Contains(text, banned) {
				t.Errorf("%q in: %s", banned, text)
			}
		}
	}
}

// A key map with an entry that types no character must not name the entry:
// at a secret's first character it would tell that character.
func TestKeyErrorsNameNoKey(t *testing.T) {
	bad := &wire.KeyMap{Map: map[string][]wire.Stroke{"p": {{0x28, 0}}}}
	if _, err := bad.Check([]byte("p")); err == nil || strings.ContainsAny(err.Error(), "0123456789") {
		t.Errorf("key map error: %v", err)
	}
	if err := wire.CheckKeys([]wire.Stroke{{0x13, 0}}); err == nil || strings.ContainsAny(err.Error(), "0123456789") {
		t.Errorf("keys error: %v", err)
	}
}

// S2: every rejected ask is in the log and the recent events with its
// reason, and the daemon is told the reason and a code.
func TestRejectedAsksAreLoggedAndTold(t *testing.T) {
	h := newHarness(t)
	d, _ := h.connectDaemon(h.target)
	stranger, _ := wire.NewSigningKey()
	rejected := func(name, code, reason string, send func() string) {
		t.Helper()
		id := send()
		m := d.read()
		if m["op"] != "rejected" || m["id"] != id || m["code"] != code || !strings.Contains(m["reason"].(string), reason) {
			t.Fatalf("%s: the daemon got %v", name, m)
		}
		h.log.wait("approvals: req "+id+" rejected", "kind=sudo", "target="+h.target.ID(), "code="+code, reason)
		for _, e := range h.b.State().Recent {
			if e.ID == id && e.State == "rejected" && strings.Contains(e.Note, reason) {
				return
			}
		}
		t.Fatalf("%s: no rejected event in %+v", name, h.b.State().Recent)
	}
	ask := func(change func(*wire.Ask), key *wire.SigningKey) func() string {
		return func() string {
			id, _ := d.askWith(key, h.target.ID(), wire.KindSudo, change)
			return id
		}
	}
	h.synced = false
	rejected("unsynced", "clock", "clock isn't set", ask(nil, h.target))
	h.synced = true
	rejected("signed by another key", "invalid", "signed by an unexpected key", ask(nil, stranger))
	rejected("expired", "expired", "expired", ask(func(a *wire.Ask) { a.Issued -= 50; a.Expires = a.Issued + 40 }, h.target))
	rejected("no lifetime", "invalid", "ask lifetime", ask(func(a *wire.Ask) { a.Expires = a.Issued + 500 }, h.target))
	// S13: the daemon checks decisions by its own clock; a minute off, none passes.
	rejected("clock behind", "skew", "90 s behind the JetKVM's", ask(func(a *wire.Ask) { a.Issued -= 90; a.Expires = a.Issued + 120 }, h.target))
	rejected("clock ahead", "skew", "90 s ahead of the JetKVM's", ask(func(a *wire.Ask) { a.Issued += 90; a.Expires = a.Issued + 120 }, h.target))

	// A duplicate, then one more than may be open.
	id, env := d.ask(h.target, wire.KindSudo, wire.SecretNone, false)
	if m := d.read(); m["op"] != "request" {
		t.Fatalf("ask: %v", m)
	}
	rejected("duplicate", "duplicate", "duplicate ask", func() string {
		d.send(map[string]any{"op": "ask", "ask": env})
		return id
	})
	for i := 1; i < maxPending; i++ {
		d.ask(h.target, wire.KindSudo, wire.SecretNone, false)
		if m := d.read(); m["op"] != "request" {
			t.Fatalf("ask %d: %v", i, m)
		}
	}
	rejected("too many open", "busy", "8 are open", ask(nil, h.target))
}

// Task 8: what the broker used to drop without a word.
func TestDropsAreLogged(t *testing.T) {
	h := newHarness(t)
	mac := h.connectApprover(h.mac)
	mac.next("roster")
	h.log.wait("approver " + h.mac.id + " connected (direct)")
	d, _ := h.connectDaemon(h.target)
	id, _ := d.ask(h.target, wire.KindSudo, wire.SecretNone, false)
	reqEnv := envFrom(t, d.read()["request"])
	mac.next("request")

	// A decision while the clock isn't set.
	h.synced = false
	mac.decide(reqEnv, wire.Approve, h.mac.presence, "")
	h.log.wait("decision from "+h.mac.id+" dropped", "clock isn't set")
	h.synced = true

	// A decision for a request the broker doesn't have.
	other, _ := wire.Sign(h.target, "request", wire.Request{V: 1, Ask: reqEnv})
	mac.decide(other, wire.Approve, h.mac.presence, "")
	h.log.wait("decision from "+h.mac.id+" dropped", "it names no request this broker has")

	// A decision the broker refuses (a denial's key can't approve), then the
	// first valid one, then one more.
	mac.decide(reqEnv, wire.Approve, h.mac.transport, "")
	h.log.wait("req "+id+" decision-refused", "from="+h.mac.id, "reason=")
	mac.decide(reqEnv, wire.Deny, h.mac.transport, "")
	if m := d.read(); m["op"] != "decision" {
		t.Fatalf("daemon got %v", m)
	}
	h.log.wait("req " + id + " finished state=denied")
	mac.decide(reqEnv, wire.Approve, h.mac.presence, "")
	h.log.wait("req "+id+" decision-ignored", "from="+h.mac.id, "already denied")

	// What the daemon says about requests that aren't open (any more).
	d.send(map[string]any{"op": "cancel", "id": id})
	h.log.wait("req "+id+" ignored", "cancelled from the target", "already denied")
	d.send(map[string]any{"op": "done", "id": "0123456789abcdef0123456789abcdef", "ok": true})
	h.log.wait("req 0123456789abcdef0123456789abcdef done from the target ignored", "no such request")
	d.send(map[string]any{"op": "abort", "id": "not an id\nat all"})
	if got := h.log.wait("req ? abort from the target ignored"); strings.Contains(got, "at all") {
		t.Errorf("the daemon's text is in the log: %q", got)
	}
	d.send(map[string]any{"op": "frobnicate"})
	d.send(map[string]any{"op": "frobnicate"})
	d.send(map[string]any{"op": "ping"})
	d.read() // pong: both were handled
	if got := h.log.find("an op this broker doesn't know", "frobnicate"); len(got) != 1 {
		t.Errorf("unknown op logged %d times", len(got))
	}

	// Boxes: one that doesn't open, a sync too soon, then a flood (one line).
	_ = mac.conn.Write(h.ctx, mustJSON(map[string]any{"op": "box", "box": wire.Bytes(make([]byte, 200))}))
	h.log.wait("box from "+h.mac.id+" dropped", "doesn't open (200 bytes)")
	mac.sendBox(map[string]any{"op": "sync"})
	mac.sendBox(map[string]any{"op": "sync"})
	h.log.wait("sync from " + h.mac.id + " skipped")
	for i := 0; i < boxesPerWindow+5; i++ {
		mac.sendBox(map[string]any{"op": "noop"})
	}
	h.log.wait("boxes from "+h.mac.id+" dropped", "more than its 40")
	mac.conn.Close()
	h.log.wait("approver " + h.mac.id + " disconnected (direct)")
	if got := h.log.find("boxes from " + h.mac.id + " dropped"); len(got) != 1 {
		t.Errorf("the flood was logged %d times", len(got))
	}

	// The daemon's link ends.
	d.conn.Close()
	h.log.wait("target " + h.target.ID() + " disconnected")
}

// A daemon that stops reading loses its link, and the log says so.
func TestFullLinkIsLogged(t *testing.T) {
	h := newHarness(t)
	a, bEnd := net.Pipe()
	defer a.Close()
	go h.b.ServeLink(h.ctx, bEnd)
	d := &daemon{t: t, conn: a, r: newScanner(a)}
	hello := d.read()
	auth, _ := wire.Sign(h.target, "link", wire.LinkAuth{V: 1, Broker: h.b.ID(), Target: h.target.ID(),
		Nonce: decodeBytes(hello["nonce"]), Issued: time.Now().Unix()})
	d.send(map[string]any{"op": "auth", "auth": auth})
	h.log.wait("target " + h.target.ID() + " connected")
	h.b.mu.Lock()
	l := h.b.link
	h.b.mu.Unlock()
	// Nobody reads "ready": the writer waits, and the buffer fills.
	sent := 0
	for l.send(map[string]string{"op": "ping"}) {
		if sent++; sent > 2*cap(l.out) {
			t.Fatal("a link that isn't read takes messages without end")
		}
	}
	h.log.wait("target "+h.target.ID(), "its link didn't take 64 messages; closed")
}

// Turning approvals off ends the open requests in the timeline too.
func TestDisableEndsOpenRequestsInTheTimeline(t *testing.T) {
	h := newHarness(t)
	d, _ := h.connectDaemon(h.target)
	id, _ := d.ask(h.target, wire.KindSudo, wire.SecretNone, false)
	d.read()
	if err := h.b.Disable(); err != nil {
		t.Fatal(err)
	}
	h.log.wait("req "+id+" finished state=cancelled", "approvals were turned off")
	h.log.wait("approvals: off (1 open requests ended)")
}

// The recent events keep the newest lines only, oldest first.
func TestRecentEventsAreBounded(t *testing.T) {
	h := newHarness(t)
	for i := 0; i < auditSize+20; i++ {
		h.b.trace(Event{ID: "x", Step: "step", Detail: fmt.Sprint(i)})
	}
	recent := h.b.State().Recent
	if n := len(recent); n != auditSize {
		t.Fatalf("%d events", n)
	}
	for i, e := range recent {
		if e.Detail != fmt.Sprint(i+20) {
			t.Fatalf("event %d is %q, want %d", i, e.Detail, i+20)
		}
	}
	var decoded []map[string]any
	if err := json.Unmarshal(mustJSON(h.b.State().Recent), &decoded); err != nil || decoded[0]["step"] != "step" {
		t.Fatalf("events as JSON: %v %v", err, decoded[0])
	}
}
