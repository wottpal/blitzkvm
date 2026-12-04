package rig

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"

	"github.com/wottpal/blitzkvm/approval/wire"
	"github.com/wottpal/blitzkvm/pkg/emulator"
)

// The end-to-end tests run the real broker (in the emulator) and, for one
// of them, the real remote daemon: opt-in, like the rig itself.
const optInEnv = "BLITZKVM_APPROVALS_RIG"

func optIn(t *testing.T) {
	t.Helper()
	if os.Getenv(optInEnv) == "" {
		t.Skipf("set %s=1 (or run `make approvals-rig-test`) for the rig's end-to-end tests", optInEnv)
	}
}

// testTiming is short: the emulator answers at once.
func testTiming() Timing {
	return Timing{Detect: 3 * time.Second, ScreenDetect: 3 * time.Second, Picture: 2 * time.Second, Final: 5 * time.Second,
		Typing: 10 * time.Second, Exit: 5 * time.Second, Prompt: 5 * time.Second, KeepRunning: 5 * time.Second,
		Settle: 20 * time.Millisecond, Utility: 10 * time.Second, Gone: 2 * time.Second, ConfirmExpiry: 2}
}

// world is an emulator with the real broker, an owner (as the Mac app is
// one) and, when asked for, a relay.
type world struct {
	t     *testing.T
	ctx   context.Context
	srv   *emulator.Server
	base  string
	owner *testOwner
	relay *fakeRelay
	dir   string // the rig's keys
}

func newWorld(t *testing.T, withRelay bool, targets ...wire.Target) *world {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	srv, err := emulator.NewServer(emulator.Config{ListenAddr: "127.0.0.1:0", ICELoopbackOnly: true, Approvals: true,
		ApprovalsDir: t.TempDir(), ApprovalsLink: "127.0.0.1:0"})
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = srv.ListenAndServe(ctx) }()
	for deadline := time.Now().Add(3 * time.Second); srv.BaseURL() == "" && time.Now().Before(deadline); {
		time.Sleep(5 * time.Millisecond)
	}
	w := &world{t: t, ctx: ctx, srv: srv, base: srv.BaseURL(), dir: t.TempDir()}
	relayURL := ""
	if withRelay {
		w.relay = newFakeRelay(t)
		relayURL = w.relay.url
	}
	w.owner = newTestOwner(t, srv.Approvals().Identity())
	if err := srv.Approvals().Enable(w.owner.genesis(relayURL, targets)); err != nil {
		t.Fatal(err)
	}
	w.owner.connect(ctx, w.base)
	return w
}

// enroll joins the rig with a new pairing code of the owner's, as `enroll` does.
func (w *world) enroll(direct, relay string) (*Identity, error) {
	w.t.Helper()
	code := w.owner.invite(direct, relay)
	return Enroll(w.ctx, EnrollOptions{Dir: w.dir, Pairing: code, Timeout: 10 * time.Second, Logf: w.t.Logf})
}

// approver starts the enrolled rig's channels.
func (w *world) approver(id *Identity) *Approver {
	w.t.Helper()
	a := NewApprover(id, w.dir)
	if err := a.Start(w.ctx); err != nil {
		w.t.Fatal(err)
	}
	if !a.WaitUp(w.ctx, 5*time.Second) {
		w.t.Fatalf("no channel came up: %s / %s", a.LastError(RouteDirect), a.LastError(RouteRelay))
	}
	return a
}

// approvalInputs are what the broker pressed on the emulated target.
func (w *world) approvalInputs() []string {
	var got []string
	for _, in := range w.srv.Inputs() {
		if in.Channel == "approvals" {
			got = append(got, in.Type+" "+in.Data)
		}
	}
	return got
}

// testOwner is the owner's Mac app, as far as pairing goes.
type testOwner struct {
	t                   *testing.T
	presence, transport *wire.SigningKey
	seal                *wire.SealKey
	broker              wire.Broker
	asOwner             bool // admit the next device as an owner too
	mu                  sync.Mutex
	roster              wire.Roster
	genesisEnv          *wire.Envelope
	tokens              map[string][]byte
	ws                  *websocket.Conn
	writeMu             sync.Mutex
	admitted            chan string
}

func newTestOwner(t *testing.T, broker wire.Broker) *testOwner {
	o := &testOwner{t: t, broker: broker, tokens: map[string][]byte{}, admitted: make(chan string, 8)}
	o.presence, _ = wire.NewSigningKey()
	o.transport, _ = wire.NewSigningKey()
	o.seal, _ = wire.NewSealKey()
	return o
}

func (o *testOwner) id() string { return o.presence.ID() }

func (o *testOwner) genesis(relay string, targets []wire.Target) *wire.Envelope {
	o.roster = wire.Roster{V: 1, Seq: 1, Issued: time.Now().Unix(), Broker: o.broker, Relay: relay, Owners: []string{o.id()},
		Approvers: []wire.Approver{{ID: o.id(), Name: "Owner's Mac", Platform: "macos", Presence: o.presence.Public(),
			Transport: o.transport.Public(), Seal: o.seal.Public()}}, Targets: targets}
	env, err := wire.Sign(o.presence, "roster", o.roster)
	if err != nil {
		o.t.Fatal(err)
	}
	o.genesisEnv = env
	return env
}

func (o *testOwner) send(msg any) {
	data, _ := json.Marshal(msg)
	box, _ := wire.SealBox(o.broker.Seal, data)
	o.writeMu.Lock()
	defer o.writeMu.Unlock()
	_ = o.ws.WriteJSON(map[string]any{"op": "box", "box": wire.Bytes(box)})
}

func (o *testOwner) connect(ctx context.Context, base string) {
	url, _ := directURL(base)
	ws, _, err := websocket.DefaultDialer.Dial(url, nil)
	if err != nil {
		o.t.Fatal(err)
	}
	o.ws = ws
	var hello struct {
		Nonce wire.Bytes `json:"nonce"`
	}
	_ = ws.ReadJSON(&hello)
	auth, _ := wire.Sign(o.transport, "hello", wire.HelloAuth{V: 1, Broker: o.broker.ID, Approver: o.id(), Nonce: hello.Nonce,
		Issued: time.Now().Unix()})
	_ = ws.WriteJSON(map[string]any{"op": "auth", "auth": auth})
	go func() {
		<-ctx.Done()
		ws.Close()
	}()
	go o.serve()
}

// serve admits every device that enrolls with one of the owner's tokens,
// after checking its MAC, as the Mac app does when the owner clicks Add.
func (o *testOwner) serve() {
	for {
		var f struct {
			Op  string     `json:"op"`
			Box wire.Bytes `json:"box"`
		}
		if err := o.ws.ReadJSON(&f); err != nil {
			return
		}
		data, err := o.seal.OpenBox(f.Box)
		if err != nil {
			continue
		}
		var m struct {
			Op     string         `json:"op"`
			Enroll *wire.Envelope `json:"enroll"`
		}
		if json.Unmarshal(data, &m) != nil || m.Op != "enrolling" || m.Enroll == nil {
			continue
		}
		var peek, e wire.Enroll
		if m.Enroll.Peek(&peek) != nil || m.Enroll.Verify("enroll", peek.Approver.Presence, &e) != nil {
			continue
		}
		o.mu.Lock()
		token := o.tokens[string(e.Pairing)]
		if token == nil || !wire.CheckEnrollMAC(token, &e) {
			o.mu.Unlock()
			continue
		}
		delete(o.tokens, string(e.Pairing))
		o.roster.Seq++
		o.roster.Issued = time.Now().Unix()
		o.roster.Approvers = append(o.roster.Approvers, e.Approver)
		if o.asOwner {
			o.roster.Owners = append(o.roster.Owners, e.Approver.ID)
		}
		env, _ := wire.Sign(o.presence, "roster", o.roster)
		o.mu.Unlock()
		o.send(map[string]any{"op": "roster", "roster": env})
		o.admitted <- e.Approver.ID
	}
}

// invite makes a pairing code, as the Mac app's sheet shows it.
func (o *testOwner) invite(direct, relay string) string {
	token := wire.Nonce(32)
	o.mu.Lock()
	o.tokens[string(wire.PairingHash(token))] = token
	seq := o.roster.Seq
	o.mu.Unlock()
	pairing, _ := wire.Sign(o.presence, "pairing", wire.Pairing{V: 1, Hash: wire.PairingHash(token), Expires: time.Now().Unix() + 300})
	o.send(map[string]any{"op": "pairing", "pairing": pairing})
	// The broker must have the pairing before a device enrolls with it.
	time.Sleep(100 * time.Millisecond)
	inv := Invite{V: 1, Broker: o.broker, Name: "Mac mini JetKVM", Direct: direct, Relay: relay, Token: token, Owner: o.id(), Seq: seq}
	return inv.String()
}

// fakeRelay passes boxes between the broker and approvers, as relay/ does,
// and checks every login's signature.
type fakeRelay struct {
	t         *testing.T
	url       string
	mu        sync.Mutex
	broker    *websocket.Conn
	brokerMu  sync.Mutex
	approvers map[string]*websocket.Conn
	allowed   map[string][]byte // approver id -> transport key
}

func newFakeRelay(t *testing.T) *fakeRelay {
	r := &fakeRelay{t: t, approvers: map[string]*websocket.Conn{}, allowed: map[string][]byte{}}
	srv := httptest.NewServer(http.HandlerFunc(r.serve))
	t.Cleanup(srv.Close)
	r.url = srv.URL
	return r
}

func (r *fakeRelay) toBroker(msg any) bool {
	r.mu.Lock()
	b := r.broker
	r.mu.Unlock()
	if b == nil {
		return false
	}
	r.brokerMu.Lock()
	defer r.brokerMu.Unlock()
	return b.WriteJSON(msg) == nil
}

func (r *fakeRelay) serve(w http.ResponseWriter, req *http.Request) {
	parts := strings.Split(strings.Trim(req.URL.Path, "/"), "/") // v1 b {broker} ...
	if len(parts) < 4 || parts[0] != "v1" || parts[1] != "b" {
		http.NotFound(w, req)
		return
	}
	brokerID := parts[2]
	if parts[3] == "enroll" && req.Method == http.MethodPost {
		var body struct {
			Box     wire.Bytes `json:"box"`
			Pairing wire.Bytes `json:"pairing"`
		}
		if json.NewDecoder(req.Body).Decode(&body) != nil || len(body.Box) == 0 || len(body.Pairing) != 32 {
			http.Error(w, "box", http.StatusBadRequest)
			return
		}
		if !r.toBroker(map[string]any{"op": "from", "from": "", "box": body.Box}) {
			http.Error(w, "no broker", http.StatusServiceUnavailable)
		}
		return
	}
	upgrader := websocket.Upgrader{}
	c, err := upgrader.Upgrade(w, req, nil)
	if err != nil {
		return
	}
	defer c.Close()
	nonce := wire.Nonce(32)
	_ = c.WriteJSON(map[string]any{"op": "hello", "nonce": wire.Bytes(nonce)})
	var first struct {
		Op   string         `json:"op"`
		Auth *wire.Envelope `json:"auth"`
	}
	if c.ReadJSON(&first) != nil || first.Op != "auth" || first.Auth == nil {
		return
	}
	var auth wire.RelayAuth
	if first.Auth.Peek(&auth) != nil || auth.Broker != brokerID || auth.Endpoint != "socket" || string(auth.Nonce) != string(nonce) {
		return
	}
	switch {
	case parts[3] == "ws":
		if wire.KID(auth.Key) != brokerID || first.Auth.Verify("relay", auth.Key, nil) != nil || auth.Role != "broker" {
			return
		}
		r.mu.Lock()
		r.broker = c
		r.mu.Unlock()
		r.brokerMu.Lock()
		_ = c.WriteJSON(map[string]string{"op": "ready"})
		r.brokerMu.Unlock()
		for {
			var m struct {
				Op        string     `json:"op"`
				To        string     `json:"to"`
				Box       wire.Bytes `json:"box"`
				Approvers []struct {
					ID        string     `json:"id"`
					Transport wire.Bytes `json:"transport"`
				} `json:"approvers"`
			}
			if c.ReadJSON(&m) != nil {
				return
			}
			switch m.Op {
			case "allow":
				r.mu.Lock()
				r.allowed = map[string][]byte{}
				for _, a := range m.Approvers {
					r.allowed[a.ID] = a.Transport
				}
				r.mu.Unlock()
			case "send":
				r.mu.Lock()
				to := r.approvers[m.To]
				r.mu.Unlock()
				if to != nil {
					_ = to.WriteJSON(map[string]any{"op": "box", "box": m.Box})
				}
			}
		}
	case parts[3] == "approver" && len(parts) == 5:
		id := parts[4]
		r.mu.Lock()
		key := r.allowed[id]
		r.mu.Unlock()
		if key == nil || auth.Role != "approver" || auth.Approver != id || first.Auth.Verify("relay", key, nil) != nil {
			return // closed without a word, as the relay does
		}
		_ = c.WriteJSON(map[string]string{"op": "ready"})
		r.mu.Lock()
		r.approvers[id] = c
		r.mu.Unlock()
		for {
			_, data, err := c.ReadMessage()
			if err != nil {
				return
			}
			// Exactly this text gets a pong (the Worker's auto-response).
			if string(data) == `{"op":"ping"}` {
				_ = c.WriteMessage(websocket.TextMessage, []byte(`{"op":"pong"}`))
				continue
			}
			var m struct {
				Op  string     `json:"op"`
				Box wire.Bytes `json:"box"`
			}
			if json.Unmarshal(data, &m) == nil && m.Op == "box" {
				r.toBroker(map[string]any{"op": "from", "from": id, "box": m.Box})
			}
		}
	}
}

// fakeTarget is a remote daemon on the host link: it signs asks, checks
// decisions against its roster as the real one does, and sends steps.
type fakeTarget struct {
	t        *testing.T
	key      *wire.SigningKey
	conn     net.Conn
	writeMu  sync.Mutex
	mu       sync.Mutex
	roster   *wire.Roster
	asks     map[string]*fakeAsk
	steps    map[int]chan stepReply
	stepSeq  int
	onUnlock func(approver string)
}

type stepReply struct {
	OK    bool   `json:"ok"`
	Typed int    `json:"typed"`
	Error string `json:"error"`
}

type fakeAsk struct {
	id       string
	ask      wire.Ask
	env      *wire.Envelope
	verified *wire.Verified
	// decided carries the verified decision; closed without one when the
	// broker rejected the ask.
	decided chan *wire.Decision
}

func newFakeTarget(t *testing.T) *fakeTarget {
	key, _ := wire.NewSigningKey()
	return &fakeTarget{t: t, key: key, asks: map[string]*fakeAsk{}, steps: map[int]chan stepReply{}}
}

func (f *fakeTarget) target() wire.Target {
	return wire.Target{ID: f.key.ID(), Name: "Mac mini", Key: f.key.Public()}
}

func (f *fakeTarget) send(m any) {
	data, _ := json.Marshal(m)
	f.writeMu.Lock()
	defer f.writeMu.Unlock()
	_, _ = f.conn.Write(append(data, '\n'))
}

func (f *fakeTarget) connect(ctx context.Context, addr, brokerID string) {
	conn, err := net.Dial("tcp", addr)
	if err != nil {
		f.t.Fatal(err)
	}
	f.conn = conn
	go func() {
		<-ctx.Done()
		conn.Close()
	}()
	lines := bufio.NewScanner(conn)
	lines.Buffer(make([]byte, 4096), 256<<10)
	type linkMsg struct {
		Op       string         `json:"op"`
		Nonce    wire.Bytes     `json:"nonce"`
		Roster   *wire.Envelope `json:"roster"`
		Request  *wire.Envelope `json:"request"`
		Decision *wire.Envelope `json:"decision"`
		Unlock   *wire.Envelope `json:"unlock"`
		ID       string         `json:"id"`
		Seq      int            `json:"seq"`
		stepReply
	}
	read := func() *linkMsg {
		if !lines.Scan() {
			return nil
		}
		var m linkMsg
		_ = json.Unmarshal(lines.Bytes(), &m)
		return &m
	}
	hello := read()
	if hello == nil {
		f.t.Fatal("no hello on the link")
	}
	auth, _ := wire.Sign(f.key, "link", wire.LinkAuth{V: 1, Broker: brokerID, Target: f.key.ID(), Nonce: hello.Nonce, Issued: time.Now().Unix()})
	f.send(map[string]any{"op": "auth", "auth": auth})
	ready := read()
	if ready == nil || ready.Op != "ready" {
		f.t.Fatalf("link: %+v", ready)
	}
	f.takeRoster(ready.Roster)
	go func() {
		for {
			m := read()
			if m == nil {
				return
			}
			switch m.Op {
			case "ping":
				f.send(map[string]string{"op": "pong"})
			case "roster":
				f.takeRoster(m.Roster)
			case "request":
				f.mu.Lock()
				roster := f.roster
				f.mu.Unlock()
				if v, err := wire.VerifyRequest(roster, m.Request, time.Now()); err == nil {
					f.mu.Lock()
					if a := f.asks[v.Ask.ID]; a != nil {
						a.verified = v
					}
					f.mu.Unlock()
				}
			case "rejected":
				f.mu.Lock()
				a := f.asks[m.ID]
				delete(f.asks, m.ID)
				f.mu.Unlock()
				if a != nil {
					close(a.decided)
				}
			case "decision":
				f.mu.Lock()
				a, roster := f.asks[m.ID], f.roster
				f.mu.Unlock()
				if a == nil || a.verified == nil {
					continue
				}
				// The target checks every decision itself.
				if d, err := wire.VerifyDecision(roster, a.verified, m.Decision, time.Now()); err == nil {
					f.mu.Lock()
					delete(f.asks, m.ID)
					f.mu.Unlock()
					a.decided <- d
				}
			case "stepped":
				f.mu.Lock()
				ch := f.steps[m.Seq]
				delete(f.steps, m.Seq)
				f.mu.Unlock()
				if ch != nil {
					ch <- m.stepReply
				}
			case "unlock":
				f.mu.Lock()
				roster, onUnlock := f.roster, f.onUnlock
				f.mu.Unlock()
				if u, err := wire.VerifyUnlock(roster, m.Unlock, f.key.ID(), time.Now()); err == nil && onUnlock != nil {
					go onUnlock(u.Approver)
				}
			}
		}
	}()
}

func (f *fakeTarget) takeRoster(env *wire.Envelope) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if next, err := wire.AcceptRoster(f.roster, env); err == nil {
		f.roster = next
	}
}

// raise signs and sends an ask; lifetime in seconds.
func (f *fakeTarget) raise(ask wire.Ask, lifetime int64) *fakeAsk {
	now := time.Now().Unix()
	ask.V, ask.ID, ask.Target, ask.Nonce, ask.Issued, ask.Expires = 1, wire.RandomID(), f.key.ID(), wire.Nonce(32), now, now+lifetime
	if ask.Secret == "" {
		ask.Secret = wire.SecretNone
	}
	env, err := wire.Sign(f.key, "ask", ask)
	if err != nil {
		f.t.Fatal(err)
	}
	a := &fakeAsk{id: ask.ID, ask: ask, env: env, decided: make(chan *wire.Decision, 1)}
	f.mu.Lock()
	f.asks[ask.ID] = a
	f.mu.Unlock()
	f.send(map[string]any{"op": "ask", "ask": env})
	return a
}

// step sends one step and waits for the broker's answer.
func (f *fakeTarget) step(id string, step wire.Step) stepReply {
	f.mu.Lock()
	f.stepSeq++
	seq := f.stepSeq
	ch := make(chan stepReply, 1)
	f.steps[seq] = ch
	f.mu.Unlock()
	f.send(map[string]any{"op": "step", "id": id, "seq": seq, "step": step})
	select {
	case r := <-ch:
		return r
	case <-time.After(5 * time.Second):
		return stepReply{Error: "no answer"}
	}
}

func (f *fakeTarget) done(id string, ok bool, note string) {
	f.send(map[string]any{"op": "done", "id": id, "ok": ok, "note": note})
}

func (f *fakeTarget) cancel(id string) {
	f.mu.Lock()
	delete(f.asks, id)
	f.mu.Unlock()
	f.send(map[string]any{"op": "cancel", "id": id})
}

// fakeMac is the remote Mac behind the fake target: what the rig's
// commands find and change there, and how its prompts behave. It follows
// remote/README.md; the knobs make it misbehave for negative controls.
type fakeMac struct {
	t      *testing.T
	target *fakeTarget

	mu           sync.Mutex
	onePassword  string // unlocked, locked, off
	keep         string // 1, 0, unset
	screenLocked bool
	files        map[string][]byte
	openConfirms int
	granted      bool
	killDialog   chan struct{}
	stopOp       func()   // ends the running op, as its pid file lets the rig
	commands     []string // names of the commands that ran

	// Knobs.
	promptLife          time.Duration // how long 1Password keeps an unanswered prompt
	dialogTakesPassword bool          // the dialog accepts whatever is typed
	strangerOp          string        // a prompt's detail names this command, not the rig's
	notGrantable        bool          // sudo asks can't be granted
	opStartsOnePassword bool          // op run without 1Password starts it (locked)
	otherOp             bool          // another op is running
	lockFails           bool          // the lock script doesn't lock
	dialogNote          string        // the dialog's request fails with this note instead
	opExit              string        // the op script's exit file says this instead of op's status
}

const fakeWorkDir = "/tmp/approvals-rig.fake"

var (
	fakeDisplay      = wire.Size{W: 1504, H: 948}
	fakePrompt       = wire.Rect{X: 552, Y: 219, W: 400, H: 346}
	fakeLockedPrompt = wire.Rect{X: 552, Y: 191, W: 400, H: 402}
	fakeKeyMap       = func() *wire.KeyMap {
		m := map[string][]wire.Stroke{"-": {{0x2D, 0}}}
		for c := 'a'; c <= 'z'; c++ {
			m[string(c)] = []wire.Stroke{{byte(0x04 + c - 'a'), 0}}
		}
		return &wire.KeyMap{Map: m}
	}()
)

func newFakeMac(t *testing.T, target *fakeTarget) *fakeMac {
	m := &fakeMac{t: t, target: target, onePassword: "unlocked", keep: "unset", files: map[string][]byte{},
		promptLife: 700 * time.Millisecond}
	target.onUnlock = m.unlockAsked
	return m
}

func (m *fakeMac) Describe() string { return "a scripted Mac (test)" }
func (m *fakeMac) Close() error     { return nil }

func (m *fakeMac) ran(name string) int {
	m.mu.Lock()
	defer m.mu.Unlock()
	n := 0
	for _, c := range m.commands {
		if c == name {
			n++
		}
	}
	return n
}

// Start runs a command as the fake Mac would.
func (m *fakeMac) Start(_ context.Context, c Cmd) (*Proc, error) {
	// A command the rig built must run what the fake assumes it runs.
	for name, value := range c.Args {
		if c.Name == CmdKeepWrite {
			continue // its value is a meaning (1, 0, unset), not the script's words
		}
		for _, part := range strings.Split(value, "\n") {
			if part != "" && !strings.Contains(c.Script, part) {
				m.t.Errorf("command %s: its script lacks its %s (%q)", c.Name, name, part)
			}
		}
	}
	m.mu.Lock()
	m.commands = append(m.commands, c.Name)
	m.mu.Unlock()
	p := newProc(c)
	p.mark()
	interrupted := make(chan struct{})
	var once sync.Once
	p.interrupt = func() { once.Do(func() { close(interrupted) }) }
	p.kill = p.interrupt
	go func() { p.finish(m.run(c, p, interrupted), nil) }()
	return p, nil
}

func (m *fakeMac) run(c Cmd, p *Proc, interrupted <-chan struct{}) int {
	say := func(format string, args ...any) { p.addLine(fmt.Sprintf(format, args...)) }
	// password is sudo's own prompt after a denial: it waits for a person.
	password := func() int {
		say("Password:")
		<-interrupted
		return 1
	}
	switch c.Name {
	case CmdPreflight:
		for _, line := range []string{"user=alex", "console=alex", "macos=27.0", "remote=yes", "sudo=yes", "op=/opt/homebrew/bin/op", "awk=yes"} {
			say("%s", line)
		}
	case CmdConfirm:
		m.mu.Lock()
		if m.openConfirms >= 3 {
			m.mu.Unlock()
			say("BlitzKVM: too many open requests")
			return 2
		}
		m.openConfirms++
		m.mu.Unlock()
		defer func() {
			m.mu.Lock()
			m.openConfirms--
			m.mu.Unlock()
		}()
		var lifetime int64
		fmt.Sscan(c.Args["timeout"], &lifetime)
		a := m.target.raise(wire.Ask{Kind: wire.KindConfirm, Title: c.Args["question"],
			Requester: &wire.Requester{UID: 501, User: "alex", Chain: []wire.Process{{PID: 4242, Name: "blitzkvm-remote"}}}}, lifetime)
		say("BlitzKVM: approve on your iPhone or Mac (code %s)…", wire.Code(a.env.Digest()))
		select {
		case d := <-a.decided:
			switch {
			case d == nil:
				return 2
			case d.Decision == wire.Approve:
				return 0
			}
			return 1
		case <-time.After(time.Duration(lifetime)*time.Second + 300*time.Millisecond):
			say("BlitzKVM: nobody answered in time")
			return 2
		case <-interrupted:
			m.target.cancel(a.id)
			return 130
		}
	case CmdSudo, CmdCollectLogs:
		title := SudoTitle(c.Args["marker"])
		if c.Name == CmdCollectLogs {
			title = LogsTitle(c.Args["marker"])
		}
		a := m.target.raise(wire.Ask{Kind: wire.KindSudo, Title: title, Detail: "Run by sudo ← sh ← sshd-session"}, 60)
		select {
		case d := <-a.decided:
			if d == nil || d.Decision != wire.Approve {
				return password()
			}
		case <-interrupted:
			m.target.cancel(a.id)
			return 130
		}
		if c.Name == CmdCollectLogs {
			old := time.Now().Add(-time.Hour).UTC().Format(time.RFC3339)
			now := time.Now().UTC().Format(time.RFC3339)
			for _, line := range []string{"==> " + remoteLog + " <==", old + " an old line", now + " asked sudo 0123", "its output, without a time",
				"", "==> " + remoteAgentLog + " <==", now + " [501] started 1Password"} {
				say("%s", line)
			}
		}
	case CmdSudoGrant:
		a := m.target.raise(wire.Ask{Kind: wire.KindSudo, Title: SudoTitle(c.Args["first"]), Grantable: !m.notGrantable}, 60)
		select {
		case d := <-a.decided:
			if d == nil || d.Decision != wire.Approve {
				return password()
			}
			m.granted = d.Grant == wire.MaxGrant
		case <-interrupted:
			m.target.cancel(a.id)
			return 130
		}
		say("%s0", GrantFirstExit)
		say("%s", GrantSecond)
		if !m.granted {
			second := m.target.raise(wire.Ask{Kind: wire.KindSudo, Title: SudoTitle(c.Args["second"])}, 60)
			select {
			case d := <-second.decided:
				if d == nil || d.Decision != wire.Approve {
					return password()
				}
			case <-interrupted:
				m.target.cancel(second.id)
				return 130
			}
		}
		say("%s0", GrantSecondExit)
	case CmdOp:
		return m.opScript(c, p, interrupted)
	case CmdStopOp:
		m.mu.Lock()
		stop := m.stopOp
		m.mu.Unlock()
		if stop != nil {
			stop()
		}
	case CmdOpRunning:
		// What the real command prints: `op daemon` is filtered out there
		// (TestOpRunningIgnoresTheDaemon).
		if m.otherOp {
			say("7001 /opt/homebrew/bin/op item get deploy-key")
		}
	case CmdOnePassword:
		m.mu.Lock()
		defer m.mu.Unlock()
		say("%s", map[bool]string{true: "yes", false: "no"}[m.onePassword != "off"])
	case CmdQuitOnePass:
		m.mu.Lock()
		m.onePassword = "off"
		keep := m.keep == "1"
		m.mu.Unlock()
		if keep {
			// The agent starts it again a moment later, locked.
			time.AfterFunc(300*time.Millisecond, func() {
				m.mu.Lock()
				m.onePassword = "locked"
				m.mu.Unlock()
			})
		}
		say("quit")
	case CmdStartOnePass:
		m.mu.Lock()
		m.onePassword = "locked"
		m.mu.Unlock()
		say("yes")
	case CmdKeepRead:
		m.mu.Lock()
		defer m.mu.Unlock()
		say("%s", m.keep)
	case CmdKeepWrite:
		m.mu.Lock()
		m.keep = c.Args["value"]
		m.mu.Unlock()
	case CmdScreenLocked:
		m.mu.Lock()
		defer m.mu.Unlock()
		say("%s", map[bool]string{true: "locked", false: "unlocked"}[m.screenLocked])
	case CmdWorkDir:
		say("%s", fakeWorkDir)
	case CmdPutFile:
		m.mu.Lock()
		m.files[c.Args["path"]] = c.Stdin
		m.mu.Unlock()
	case CmdReadFile:
		m.mu.Lock()
		data, ok := m.files[c.Args["path"]]
		m.mu.Unlock()
		if !ok {
			return 1
		}
		say("%s", strings.TrimSpace(string(data)))
	case CmdOpenInTerminal:
		m.mu.Lock()
		script := string(m.files[c.Args["path"]])
		m.mu.Unlock()
		switch {
		case strings.Contains(script, "with administrator privileges"):
			go m.dialog()
		case strings.Contains(script, "SACLockScreenImmediate"):
			m.mu.Lock()
			m.screenLocked = !m.lockFails
			m.files[fakeWorkDir+"/"+lockExitFile] = []byte("0\n")
			m.mu.Unlock()
		default:
			return 1
		}
	case CmdKillPidFile:
		m.mu.Lock()
		kill := m.killDialog
		m.killDialog = nil
		m.mu.Unlock()
		if kill == nil {
			return 1
		}
		close(kill)
	case CmdRemoveFiles:
		m.mu.Lock()
		defer m.mu.Unlock()
		for _, f := range strings.Split(c.Args["files"], "\n") {
			delete(m.files, f)
		}
		if c.Args["dir"] != "" && len(m.files) > 0 {
			say("rmdir: %s: Directory not empty", c.Args["dir"])
			return 1
		}
	default:
		m.t.Errorf("the fake Mac doesn't know the command %q", c.Name)
		return 127
	}
	return 0
}

// opLine is how the op script runs op (Commands.OpScript).
var opLine = regexp.MustCompile(`" '([^']+)' (whoami|vault list) >/dev/null 2>&1\n`)

// opScript is the trigger starting the rig's op script over SSH, in the
// background, and waiting for its exit file: op's pid and exit status go
// to files, and the trigger exits with what the exit file says.
func (m *fakeMac) opScript(c Cmd, p *Proc, interrupted <-chan struct{}) int {
	m.mu.Lock()
	script := string(m.files[c.Args["path"]])
	m.mu.Unlock()
	found := opLine.FindStringSubmatch(script)
	if found == nil || !strings.Contains(script, "dir="+shellQuote(fakeWorkDir)+"\n") {
		m.t.Errorf("the op script doesn't run op as the fake expects:\n%s", script)
		p.addLine(opErrLine + "no exit status")
		return 124
	}
	// Over SSH, osascript raises a privacy prompt that takes the focus, and
	// op started in Terminal raises no 1Password prompt.
	if !strings.Contains(c.Script, opLaunch(c.Args["path"])) || strings.Contains(c.Script+script, "osascript") ||
		strings.Contains(c.Script+script, "Terminal") {
		m.t.Errorf("the op script must start over SSH in the background, without Terminal or osascript:\n%s\n%s", c.Script, script)
		p.addLine(opErrLine + "no exit status")
		return 124
	}
	stopped := make(chan struct{})
	var once sync.Once
	stop := func() { once.Do(func() { close(stopped) }) }
	m.mu.Lock()
	m.stopOp = stop
	m.files[c.Args["pidFile"]] = []byte("7200\n")
	m.mu.Unlock()
	p.addLine(OpPidLine + "7200")
	// The trigger's trap: an interrupt ends op through the pid file.
	done := make(chan struct{})
	defer close(done)
	go func() {
		select {
		case <-interrupted:
			stop()
		case <-done:
		}
	}()
	status := fmt.Sprint(m.op(found[1]+" "+found[2], stopped))
	m.mu.Lock()
	m.stopOp = nil
	if m.opExit != "" {
		status = m.opExit
	}
	m.files[c.Args["exitFile"]] = []byte(status + "\n")
	m.mu.Unlock()
	p.addLine(OpExitLine + status)
	exit := 0
	fmt.Sscan(status, &exit)
	return exit
}

// op is the 1Password CLI: it blocks while the app's prompt is up. It ends
// with SIGTERM's 143 when the rig stops it.
func (m *fakeMac) op(command string, stopped <-chan struct{}) int {
	m.mu.Lock()
	state := m.onePassword
	if state == "off" && m.opStartsOnePassword {
		m.onePassword, state = "locked", "locked"
	}
	m.mu.Unlock()
	if state == "off" {
		time.Sleep(30 * time.Millisecond)
		return 1 // no app to connect to, and no prompt
	}
	if m.strangerOp != "" {
		command = m.strangerOp
	}
	ask := wire.Ask{Kind: wire.KindOnePassword, Title: "1Password access requested",
		Detail:   "A 1Password prompt is on the screen (for the CLI, the SSH agent or another app).\nProbably requested by: " + command + ", as it says itself (op ← sh ← sh ← sshd-session)",
		Evidence: &wire.Evidence{Window: &fakePrompt, Display: &fakeDisplay}}
	if state == "locked" {
		ask.Secret, ask.Evidence.Window = wire.SecretOnePassword, &fakeLockedPrompt
	}
	a := m.target.raise(ask, 60)
	closes := time.After(m.promptLife) // 1Password closes an unanswered prompt
	win := ask.Evidence.Window
	click := func(x, y float64) bool {
		return m.target.step(a.id, wire.Step{Click: &wire.Point{X: (win.X + x) / fakeDisplay.W, Y: (win.Y + y) / fakeDisplay.H}}).OK
	}
	select {
	case d := <-a.decided:
		switch {
		case d == nil || d.Decision != wire.Approve:
			// Denied: nothing happens on the screen, the prompt stays.
		case state == "unlocked":
			if !click(win.W-77, win.H-61) {
				m.target.done(a.id, false, "the JetKVM refused a step")
				break
			}
			m.target.done(a.id, true, "authorized")
			return 0
		case len(d.Secret) == 0:
			m.target.done(a.id, false, "1Password is locked; approve again with its password attached")
		default:
			ok := click(win.W/2, 44) && click(win.W/2, win.H-100) &&
				m.target.step(a.id, wire.Step{Secret: fakeKeyMap}).OK &&
				m.target.step(a.id, wire.Step{Keys: []wire.Stroke{{0x28, 0}}}).OK
			if !ok {
				m.target.done(a.id, false, "the JetKVM refused a step")
				break
			}
			// No one's password: 1Password keeps its field.
			m.target.done(a.id, false, "1Password didn't take the password")
		}
	case <-closes:
		m.target.cancel(a.id)
		return 1
	case <-stopped:
		m.target.cancel(a.id)
		return 143
	}
	select {
	case <-closes:
		return 1
	case <-stopped:
		return 143
	}
}

// dialog is the password dialog the rig's script raises, until the rig
// ends its osascript.
func (m *fakeMac) dialog() {
	kill := make(chan struct{})
	m.mu.Lock()
	m.killDialog = kill
	m.files[fakeWorkDir+"/"+dialogPidFile] = []byte("7100\n")
	m.mu.Unlock()
	ended := func(status string) {
		m.mu.Lock()
		m.files[fakeWorkDir+"/"+dialogExitFile] = []byte(status + "\n")
		m.mu.Unlock()
	}
	a := m.target.raise(wire.Ask{Kind: wire.KindSecurityAgent, Title: "macOS asks for your password", Secret: wire.SecretMac,
		Detail:   "A macOS password dialog (com.apple.SecurityAgent) has the keyboard.",
		Evidence: &wire.Evidence{SecureInput: &wire.SecureInput{PID: 7000, Bundle: "com.apple.SecurityAgent"}, Display: &fakeDisplay}}, 120)
	select {
	case d := <-a.decided:
		if d != nil && d.Decision == wire.Approve && len(d.Secret) > 0 {
			m.target.step(a.id, wire.Step{Secret: fakeKeyMap})
			m.target.step(a.id, wire.Step{Keys: []wire.Stroke{{0x28, 0}}})
			if m.dialogTakesPassword {
				m.target.done(a.id, true, "the dialog took the password")
				ended("0")
				return
			}
			note := "the dialog is still there; was the password right?"
			if m.dialogNote != "" {
				note = m.dialogNote
			}
			m.target.done(a.id, false, note)
		}
	case <-kill:
		m.target.cancel(a.id)
		ended("143")
		return
	}
	<-kill
	ended("143")
}

// unlockAsked: an approver's signed unlock request reached the target.
func (m *fakeMac) unlockAsked(approver string) {
	m.mu.Lock()
	locked := m.screenLocked
	m.mu.Unlock()
	if !locked {
		return
	}
	a := m.target.raise(wire.Ask{Kind: wire.KindUnlock, Title: "Unlock Mac mini", Detail: "Requested by the test rig", Secret: wire.SecretMac,
		RequestedBy: approver, Evidence: &wire.Evidence{Locked: true, Display: &fakeDisplay}}, 120)
	d := <-a.decided
	if d == nil || d.Decision != wire.Approve || len(d.Secret) == 0 {
		return
	}
	m.target.step(a.id, wire.Step{Keys: []wire.Stroke{{0, 0x02}}}) // a Shift tap wakes the display
	m.target.step(a.id, wire.Step{Secret: fakeKeyMap})
	m.target.step(a.id, wire.Step{Keys: []wire.Stroke{{0x28, 0}}})
	m.target.done(a.id, false, "still locked; was the password right?")
}
