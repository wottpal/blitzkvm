package broker

// Who is told first (S20) and over which routes (S12): each test failed
// before its change.

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"runtime"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// hookConn calls onWrite before each message the broker writes to it.
type hookConn struct {
	Conn
	onWrite func(data []byte)
}

func (c hookConn) Write(ctx context.Context, data []byte) error {
	c.onWrite(data)
	return c.Conn.Write(ctx, data)
}

// sixApprovers is a harness with six approvers on direct sockets, each read
// by its client (a) and watched by hook.
func sixApprovers(t testing.TB, hook func()) (*harness, []*approverClient) {
	h := newHarness(t)
	parties := []*party{h.mac, h.phone, newParty(t), newParty(t), newParty(t), newParty(t)}
	h.setApprovers(parties...)
	h.wrap = func(c Conn) Conn {
		return hookConn{c, func(data []byte) {
			if bytes.HasPrefix(data, []byte(`{"box"`)) {
				hook()
			}
		}}
	}
	var clients []*approverClient
	for _, p := range parties {
		a := h.connectApprover(p)
		a.next("roster")
		clients = append(clients, a)
	}
	return h, clients
}

// rawDaemon authenticates on the link and leaves the broker's "ready"
// unread: the link's writer waits in that write, so whatever the broker
// sends the daemon next stays queued, where a test can count it.
func rawDaemon(t testing.TB, h *harness) (*daemon, *linkConn) {
	a, bEnd := net.Pipe()
	t.Cleanup(func() { a.Close() })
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
	// The writer has taken "ready" and waits for the daemon to read it.
	for deadline := time.Now().Add(3 * time.Second); len(l.out) > 0; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("the link's writer didn't take the ready message")
		}
	}
	return d, l
}

// S20, and the same for a new request: the daemon is told before the
// approvers, whose copies cost an HPKE seal each on the JetKVM's one core.
func TestTargetIsToldBeforeTheApprovers(t *testing.T) {
	var armed atomic.Bool
	var queued atomic.Int64 // messages waiting for the daemon when the first approver was written to
	var l *linkConn
	h, clients := sixApprovers(t, func() {
		if armed.CompareAndSwap(true, false) {
			queued.Store(int64(len(l.out)))
		}
	})
	var d *daemon
	d, l = rawDaemon(t, h)

	// A new request: "request" for the daemon is queued before any approver gets its copy.
	queued.Store(-1)
	armed.Store(true)
	id, _ := d.ask(h.target, wire.KindSudo, wire.SecretNone, false)
	var reqEnv *wire.Envelope
	for _, a := range clients {
		reqEnv = envFrom(t, a.next("request")["request"])
	}
	if n := queued.Load(); n != 1 {
		t.Fatalf("%d messages were on their way to the daemon when the first approver got the request, want 1 (its request)", n)
	}

	// The decision: queued for the daemon before any approver's status.
	queued.Store(-1)
	armed.Store(true)
	clients[0].decide(reqEnv, wire.Approve, h.mac.presence, "")
	for _, a := range clients {
		if st := a.next("status"); st["state"] != "approved" {
			t.Fatalf("status %v", st)
		}
	}
	if n := queued.Load(); n != 2 {
		t.Fatalf("%d messages were on their way to the daemon when the first approver got its status, want 2 (the request and the decision)", n)
	}
	// And they arrive in that order.
	for _, want := range []string{"ready", "request", "decision"} {
		if m := d.read(); m["op"] != want || (want == "decision" && m["id"] != id) {
			t.Fatalf("daemon got %v, want %s", m, want)
		}
	}
}

// The other side of telling the target first: it may end the request before
// the approvers have the decision's status. They still get "approved" before
// "failed". On one core, as the JetKVM has, the daemon's answer is handled
// in full while the decision's goroutine waits its turn.
func TestApproversHearOfTheDecisionBeforeItsEnd(t *testing.T) {
	defer runtime.GOMAXPROCS(runtime.GOMAXPROCS(1))
	h := newHarness(t)
	mac := h.connectApprover(h.mac)
	mac.next("roster")
	phone := h.connectApprover(h.phone)
	phone.next("roster")
	d, err := h.connectDaemon(h.target)
	if err != nil {
		t.Fatal(err)
	}
	id, _ := d.ask(h.target, wire.KindSecurityAgent, wire.SecretMac, false)
	reqEnv := envFrom(t, d.read()["request"])
	mac.next("request")
	phone.next("request")
	mac.decide(reqEnv, wire.Approve, h.mac.presence, "pw")
	if m := d.read(); m["op"] != "decision" {
		t.Fatalf("daemon got %v", m)
	}
	// The daemon can't go on (no key map, say) and says so at once.
	d.send(map[string]any{"op": "done", "id": id, "ok": false, "note": "no key map from the agent"})
	for _, a := range []*approverClient{mac, phone} {
		for _, want := range []string{"approved", "failed"} {
			if st := a.next("status"); st["state"] != want {
				t.Fatalf("status %v, want %s first", st, want)
			}
		}
	}
}

// BenchmarkDecisionToTarget measures an approval's way through the broker:
// from an approver's decision arriving on its socket to the decision line
// leaving for the daemon, with 1, 3 and 6 approvers to tell.
func BenchmarkDecisionToTarget(b *testing.B) {
	for _, n := range []int{1, 3, 6} {
		b.Run(fmt.Sprintf("approvers=%d", n), func(b *testing.B) {
			h := newHarness(b)
			h.b.cfg.Logf = func(string, ...any) {}
			parties := []*party{h.mac}
			for len(parties) < n {
				parties = append(parties, newParty(b))
			}
			h.setApprovers(parties...)
			var clients []*approverClient
			for _, p := range parties {
				a := h.connectApprover(p)
				a.next("roster")
				clients = append(clients, a)
			}
			d, err := h.connectDaemon(h.target)
			if err != nil {
				b.Fatal(err)
			}
			var total time.Duration
			b.ResetTimer()
			for i := 0; i < b.N; i++ {
				b.StopTimer()
				// The limits on asks and boxes aren't what is measured.
				h.b.mu.Lock()
				h.b.asks = nil
				clear(h.b.boxes)
				clear(h.b.pending)
				h.b.mu.Unlock()
				id, _ := d.ask(h.target, wire.KindSudo, wire.SecretNone, false)
				reqEnv := envFrom(b, d.read()["request"])
				for _, a := range clients {
					a.next("request")
				}
				box, _ := wire.SealBox(h.b.Identity().Seal, mustJSON(map[string]any{"op": "decision",
					"decision": clients[0].decision(reqEnv, nil, h.mac.presence, "")}))
				frame := mustJSON(map[string]any{"op": "box", "box": wire.Bytes(box)})
				b.StartTimer()
				start := time.Now()
				_ = clients[0].conn.Write(h.ctx, frame)
				m := d.read()
				total += time.Since(start)
				b.StopTimer()
				if m["op"] != "decision" || m["id"] != id {
					b.Fatalf("daemon got %v", m)
				}
				for _, a := range clients { // approved, then done
					a.next("status")
					a.next("status")
				}
				b.StartTimer()
			}
			b.ReportMetric(float64(total.Microseconds())/float64(b.N), "µs/decision")
		})
	}
}

// fakeRelay is the relay's end of a broker's relay connection: it reads what
// the broker asks it to send and opens the boxes.
type fakeRelay struct {
	t     testing.TB
	h     *harness
	conn  *chanConn
	mu    sync.Mutex
	sends []relayed
}

// relayed is one "send" the relay was asked for.
type relayed struct {
	to    string
	msg   map[string]any // the opened box
	push  map[string]any
	bytes int // of the "send" message
}

// newRelayHarness is a harness whose roster names a relay, connected.
func newRelayHarness(t testing.TB) (*harness, *fakeRelay) {
	h := &harness{t: t, hid: &fakeHID{}, synced: true, mac: newParty(t), phone: newParty(t), log: newTestLog(t)}
	h.target, _ = wire.NewSigningKey()
	var cancel context.CancelFunc
	h.ctx, cancel = context.WithCancel(context.Background())
	t.Cleanup(cancel)
	ends := make(chan *chanConn, 4)
	b, err := New(Config{Store: &memStore{files: map[string][]byte{}}, HID: h.hid, Logf: h.log.Logf,
		Now: h.now, Synced: func() bool { return h.synced },
		DialRelay: func(ctx context.Context, url string) (Conn, error) {
			mine, theirs := connPair()
			ends <- mine
			return theirs, nil
		}})
	if err != nil {
		t.Fatal(err)
	}
	h.b = b
	h.roster = wire.Roster{V: 1, Seq: 1, Issued: time.Now().Unix(), Broker: b.Identity(), Relay: "https://relay.example",
		Owners: []string{h.mac.id}, Approvers: []wire.Approver{h.mac.approver("Mac", "macos"), h.phone.approver("iPhone", "ios")},
		Targets: []wire.Target{{ID: h.target.ID(), Name: "Mac mini", Key: h.target.Public()}}}
	env, _ := wire.Sign(h.mac.presence, "roster", h.roster)
	if err := b.Enable(env); err != nil {
		t.Fatal(err)
	}
	go b.Run(h.ctx)
	r := &fakeRelay{t: t, h: h, conn: <-ends}
	_ = r.conn.Write(h.ctx, mustJSON(map[string]any{"op": "hello", "nonce": wire.Bytes(wire.Nonce(32))}))
	go r.run()
	h.log.wait("relay connected")
	return h, r
}

func (r *fakeRelay) run() {
	for {
		data, err := r.conn.Read(r.h.ctx)
		if err != nil {
			return
		}
		var m struct {
			Op   string         `json:"op"`
			To   string         `json:"to"`
			Box  wire.Bytes     `json:"box"`
			Push map[string]any `json:"push"`
		}
		if json.Unmarshal(data, &m) != nil || m.Op != "send" {
			continue
		}
		s := relayed{to: m.To, push: m.Push, bytes: len(data)}
		for _, p := range []*party{r.h.mac, r.h.phone} {
			if p.id == m.To {
				if msg, err := p.seal.OpenBox(m.Box); err == nil {
					_ = json.Unmarshal(msg, &s.msg)
				}
			}
		}
		r.mu.Lock()
		r.sends = append(r.sends, s)
		r.mu.Unlock()
	}
}

// count is how many sends to p carried a message that matches.
func (r *fakeRelay) count(p *party, match func(msg map[string]any) bool) int {
	r.mu.Lock()
	defer r.mu.Unlock()
	n := 0
	for _, s := range r.sends {
		if s.to == p.id && s.msg != nil && match(s.msg) {
			n++
		}
	}
	return n
}

// wait waits for a send to p that matches.
func (r *fakeRelay) wait(what string, p *party, match func(msg map[string]any) bool) {
	r.t.Helper()
	for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline); time.Sleep(5 * time.Millisecond) {
		if r.count(p, match) > 0 {
			return
		}
	}
	r.t.Fatalf("the relay got no %s", what)
}

func isRequest(id string) func(map[string]any) bool {
	return func(m map[string]any) bool {
		if m["op"] != "request" {
			return false
		}
		var req wire.Request
		var ask wire.Ask
		env, _ := json.Marshal(m["request"])
		var e wire.Envelope
		if json.Unmarshal(env, &e) != nil || e.Peek(&req) != nil || req.Ask == nil || req.Ask.Peek(&ask) != nil {
			return false
		}
		return ask.ID == id
	}
}

func TestPhoneGetsCorrectionAfterApproval(t *testing.T) {
	for _, reason := range []string{"failed", "timeout", "disconnect"} {
		t.Run(reason, func(t *testing.T) {
			h, relay := newRelayHarness(t)
			mac := h.connectApprover(h.mac)
			d, err := h.connectDaemon(h.target)
			if err != nil {
				t.Fatal(err)
			}
			id, _ := d.ask(h.target, wire.KindSecurityAgent, wire.SecretMac, false)
			req := envFrom(t, d.read()["request"])
			mac.next("request")
			mac.decide(req, wire.Approve, h.mac.presence, "pw")
			d.read()
			relay.wait("approval", h.phone, isStatus(id, "approved"))
			state := "failed"
			switch reason {
			case "failed":
				d.send(map[string]any{"op": "done", "id": id, "ok": false})
			case "timeout":
				h.offset.Store(int64(stepWindow + time.Second))
				h.b.expire()
			case "disconnect":
				state = "cancelled"
				d.conn.Close()
			}
			match := isStatus(id, state)
			relay.wait("correction", h.phone, match)
			relay.mu.Lock()
			defer relay.mu.Unlock()
			for _, s := range relay.sends {
				if s.to == h.phone.id && match(s.msg) {
					if s.push["quiet"] != true || s.push["collapse"] != id+".end" {
						t.Errorf("missing quiet replacement: %v", s.push)
					}
					if state == "cancelled" && s.msg["note"] != "the target disconnected" {
						t.Error("disconnect looks like a withdrawal")
					}
				}
			}
		})
	}
}

func isStatus(id, state string) func(map[string]any) bool {
	return func(m map[string]any) bool { return m["op"] == "status" && m["id"] == id && m["state"] == state }
}

// S12: a request isn't lost for a Mac whose direct socket is half-open. A
// request always goes through the relay as well; anything else does once
// the direct socket has been silent for longer than the app's ping.
func TestRelayCoversASilentDirectSocket(t *testing.T) {
	h, relay := newRelayHarness(t)
	mac := h.connectApprover(h.mac)
	mac.next("roster")
	d, err := h.connectDaemon(h.target)
	if err != nil {
		t.Fatal(err)
	}

	// A request goes both ways to the Mac, whose socket is fresh.
	first, _ := d.ask(h.target, wire.KindSudo, wire.SecretNone, false)
	d.read()
	mac.next("request")
	relay.wait("request for the Mac, whose direct socket may be half-open", h.mac, isRequest(first))
	relay.wait("request for the iPhone", h.phone, isRequest(first))
	h.log.wait("req " + first + " offered approvers=2 direct=1 relay=2 none=0")

	// Its end goes over the fresh direct socket only: no second copy.
	d.send(map[string]any{"op": "cancel", "id": first})
	if st := mac.next("status"); st["state"] != "cancelled" {
		t.Fatalf("status %v", st)
	}
	relay.wait("status for the iPhone", h.phone, isStatus(first, "cancelled"))
	if n := relay.count(h.mac, isStatus(first, "cancelled")); n != 0 {
		t.Fatalf("a status went through the relay for a Mac whose direct socket is alive")
	}

	// 30 s without a ping from the Mac (its app pings every 20 s): the
	// socket may be dead, so the next status takes the relay too.
	h.offset.Add(int64(30 * time.Second))
	second, _ := d.askWith(h.target, h.target.ID(), wire.KindSudo, func(a *wire.Ask) { a.Issued, a.Expires = h.now().Unix(), h.now().Unix()+60 })
	d.read()
	d.send(map[string]any{"op": "cancel", "id": second})
	relay.wait("status for the Mac, whose direct socket has been silent", h.mac, isStatus(second, "cancelled"))
	if st := mac.next("status"); st["id"] != second {
		t.Fatalf("the silent socket wasn't written to as well: %v", st)
	}

	// A ping shows the socket alive again.
	_ = mac.conn.Write(h.ctx, []byte(`{"op":"ping"}`))
	for {
		var f map[string]any
		_ = json.Unmarshal(mac.raw(), &f)
		if f["op"] == "pong" {
			break
		}
	}
	third, _ := d.askWith(h.target, h.target.ID(), wire.KindSudo, func(a *wire.Ask) { a.Issued, a.Expires = h.now().Unix(), h.now().Unix()+60 })
	d.read()
	d.send(map[string]any{"op": "cancel", "id": third})
	relay.wait("status for the iPhone", h.phone, isStatus(third, "cancelled"))
	if n := relay.count(h.mac, isStatus(third, "cancelled")); n != 0 {
		t.Fatalf("a status went through the relay though the Mac's socket had just pinged")
	}
}

// S12, a write that fails: a direct socket that takes nothing more is
// closed, the log says so, and the box goes through the relay.
func TestRelayCoversAFullDirectSocket(t *testing.T) {
	h, relay := newRelayHarness(t)
	mac := h.connectApprover(h.mac)
	mac.next("roster")
	// The Mac stops reading: its socket and the broker's queue for it fill.
	msg := map[string]any{"op": "status", "id": "0123456789abcdef0123456789abcdef", "state": "expired"}
	for i := 0; i < 300 && len(h.log.find("its direct socket didn't take")) == 0; i++ {
		h.b.deliver(h.mac.id, msg, nil, false)
	}
	h.log.wait("approver "+h.mac.id, "its direct socket didn't take 64 messages; closed")
	relay.wait("status for the Mac whose socket was full", h.mac, isStatus("0123456789abcdef0123456789abcdef", "expired"))
}

// Nobody to carry a box (no socket, no relay): the broker doesn't seal one.
func TestNoSealWithoutARoute(t *testing.T) {
	h := newHarness(t)
	// A seal key that isn't a point on the curve fails any seal: no log line
	// about it means no seal was tried.
	h.b.mu.Lock()
	h.b.roster.Approvers[1].Seal = make([]byte, 65)
	h.b.mu.Unlock()
	if via := h.b.deliver(h.phone.id, map[string]any{"op": "status"}, nil, false); via.direct || via.relay {
		t.Fatalf("delivered %+v", via)
	}
	if got := h.log.find("seal for"); len(got) != 0 {
		t.Fatalf("a box was sealed for an approver nothing reaches: %v", got)
	}
}
