package rig

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// Route is how a message reached the rig.
type Route string

const (
	RouteDirect Route = "direct"
	RouteRelay  Route = "relay"
)

// A screen's frame is up to about 116 KiB (PROTOCOL.md); the limit is far
// above it so an oversized one is recorded, not lost with the socket.
const maxFrame = 1 << 20

// The JetKVM's https certificate is its own CA's. The rig doesn't pin it:
// every box is sealed to a key from the pairing code and everything in it
// is signed, so TLS adds only privacy of the handshake here.
var dialer = &websocket.Dialer{HandshakeTimeout: 10 * time.Second,
	TLSClientConfig: &tls.Config{InsecureSkipVerify: true}} //nolint:gosec // see above

// directURL is the JetKVM's approver WebSocket for its base URL.
func directURL(base string) (string, error) {
	if !strings.Contains(base, "://") {
		base = "http://" + base
	}
	u, err := url.Parse(base)
	if err != nil || u.Host == "" {
		return "", fmt.Errorf("device address %q", base)
	}
	scheme := "ws"
	if u.Scheme == "https" {
		scheme = "wss"
	}
	return scheme + "://" + u.Host + "/approvals/v1/ws", nil
}

// relayURL is the relay's WebSocket for a Mac approver.
func relayURL(base, broker, approver string) (string, error) {
	u, err := url.Parse(strings.TrimSpace(base))
	if err != nil || u.Host == "" {
		return "", fmt.Errorf("relay URL %q", base)
	}
	scheme := "wss"
	if u.Scheme == "http" {
		scheme = "ws"
	}
	return scheme + "://" + u.Host + strings.TrimRight(u.Path, "/") + "/v1/b/" + broker + "/approver/" + approver, nil
}

// Status is one status the broker reported for a request.
type Status struct {
	At    time.Time `json:"at"`
	Route Route     `json:"route"`
	State string    `json:"state"`
	By    string    `json:"by,omitempty"`
	Note  string    `json:"note,omitempty"`
}

// Picture is the broker's picture of the screen for a request.
type Picture struct {
	At    time.Time `json:"at"`
	Route Route     `json:"route"`
	Taken int64     `json:"taken"`
	JPEG  []byte    `json:"-"`
	// FrameBytes is the WebSocket message that carried it: one over 64 KiB
	// failed the receive of Mac apps before their limit was raised.
	FrameBytes int `json:"frameBytes"`
}

// Sent is the decision the rig sent.
type Sent struct {
	At       time.Time `json:"at"`
	Route    Route     `json:"route"`
	Decision string    `json:"decision"`
	Grant    int       `json:"grant,omitempty"`
	// Secret says what was attached: "" or "wrong password".
	Secret string `json:"secret,omitempty"`
}

// Request is one request as the rig saw it.
type Request struct {
	Ask      wire.Ask
	Code     string
	Received map[Route]time.Time
	First    time.Time
	Picture  *Picture
	Sent     *Sent
	Statuses []Status
	// Claimed: a scenario took it for the request its trigger raised. The
	// rig answers nothing else.
	Claimed bool

	env      *wire.Envelope
	verified *wire.Verified
}

// ChannelEvent is a route coming up or going down.
type ChannelEvent struct {
	At    time.Time `json:"at"`
	Route Route     `json:"route"`
	Up    bool      `json:"up"`
	Note  string    `json:"note,omitempty"`
}

// Approver is the rig on its channels: it takes rosters, requests, screens
// and statuses, and sends decisions.
type Approver struct {
	id  *Identity
	dir string // where a new roster is saved ("" keeps it in memory)
	now func() time.Time

	mu       sync.Mutex
	roster   *wire.Roster
	removed  bool
	requests map[string]*Request
	order    []*Request
	events   []ChannelEvent
	conns    map[Route]*conn
	changed  chan struct{} // closed and replaced on every change
	problems []string
}

type conn struct {
	c  *websocket.Conn
	mu sync.Mutex
}

// write sends one JSON message, without a trailing newline: the relay
// answers a ping only when the message is exactly {"op":"ping"}.
func (c *conn) write(v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	_ = c.c.SetWriteDeadline(time.Now().Add(10 * time.Second))
	return c.c.WriteMessage(websocket.TextMessage, data)
}

// NewApprover makes the approver for an identity; dir is where the identity
// is saved again when the roster changes.
func NewApprover(id *Identity, dir string) *Approver {
	return &Approver{id: id, dir: dir, now: time.Now, roster: id.DecodedRoster(), requests: map[string]*Request{},
		conns: map[Route]*conn{}, changed: make(chan struct{})}
}

// Start keeps a channel on every route the identity has until ctx ends.
func (a *Approver) Start(ctx context.Context) error {
	started := 0
	if a.id.Direct != "" {
		u, err := directURL(a.id.Direct)
		if err != nil {
			return err
		}
		go a.run(ctx, RouteDirect, u)
		started++
	}
	if a.id.Relay != "" {
		u, err := relayURL(a.id.Relay, a.id.Broker.ID, a.id.ID())
		if err != nil {
			return err
		}
		go a.run(ctx, RouteRelay, u)
		started++
	}
	if started == 0 {
		return errors.New("neither the JetKVM's address nor a relay is known: pass --device")
	}
	return nil
}

func (a *Approver) signal() {
	close(a.changed)
	a.changed = make(chan struct{})
}

// wait blocks until check passes, ctx ends or the timeout runs out; check
// runs under the approver's lock.
func (a *Approver) wait(ctx context.Context, timeout time.Duration, check func() bool) bool {
	deadline := time.NewTimer(timeout)
	defer deadline.Stop()
	for {
		a.mu.Lock()
		ok, changed := check(), a.changed
		a.mu.Unlock()
		if ok {
			return true
		}
		select {
		case <-changed:
		case <-deadline.C:
			return false
		case <-ctx.Done():
			return false
		}
	}
}

func (a *Approver) run(ctx context.Context, route Route, url string) {
	backoff := time.Second
	for ctx.Err() == nil {
		up, err := a.session(ctx, route, url)
		if up {
			backoff = time.Second
		}
		note := ""
		if err != nil && ctx.Err() == nil {
			note = err.Error()
		}
		a.mu.Lock()
		// Only what changes is an event: a route that never comes up says so once.
		if a.lastNote(route) != note {
			a.events = append(a.events, ChannelEvent{At: a.now(), Route: route, Up: false, Note: note})
		}
		delete(a.conns, route)
		a.signal()
		a.mu.Unlock()
		select {
		case <-ctx.Done():
		case <-time.After(backoff):
			backoff = min(backoff*2, 5*time.Second)
		}
	}
}

func (a *Approver) lastNote(route Route) string {
	for i := len(a.events) - 1; i >= 0; i-- {
		if a.events[i].Route == route {
			if a.events[i].Up {
				return "\x00up"
			}
			return a.events[i].Note
		}
	}
	return "\x00none"
}

// session is one connection: hello, auth, ready, then boxes. up reports
// whether it got to ready.
func (a *Approver) session(ctx context.Context, route Route, url string) (up bool, err error) {
	c, _, err := dialer.DialContext(ctx, url, nil)
	if err != nil {
		return false, err
	}
	defer c.Close()
	c.SetReadLimit(maxFrame)
	done := make(chan struct{})
	defer close(done)
	go func() {
		select {
		case <-ctx.Done():
			c.Close()
		case <-done:
		}
	}()
	var frame struct {
		Op     string     `json:"op"`
		Broker string     `json:"broker"`
		Nonce  wire.Bytes `json:"nonce"`
		Box    wire.Bytes `json:"box"`
	}
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	if err := c.ReadJSON(&frame); err != nil {
		return false, err
	}
	if frame.Op != "hello" || len(frame.Nonce) != 32 {
		return false, errors.New("no hello")
	}
	var auth *wire.Envelope
	issued := a.now().Unix()
	if route == RouteDirect {
		if frame.Broker != a.id.Broker.ID {
			return false, fmt.Errorf("another device answers there (broker %s)", frame.Broker)
		}
		auth, err = wire.Sign(a.id.transport, "hello", wire.HelloAuth{V: 1, Broker: a.id.Broker.ID, Approver: a.id.ID(),
			Nonce: frame.Nonce, Issued: issued})
	} else {
		auth, err = wire.Sign(a.id.transport, "relay", wire.RelayAuth{V: 1, Role: "approver", Broker: a.id.Broker.ID,
			Approver: a.id.ID(), Endpoint: "socket", Nonce: frame.Nonce, Issued: issued})
	}
	if err != nil {
		return false, err
	}
	w := &conn{c: c}
	if err := w.write(map[string]any{"op": "auth", "auth": auth}); err != nil {
		return false, err
	}
	// The broker closes without a word when the rig isn't an approver (yet).
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	for {
		_, data, err := c.ReadMessage()
		if err != nil {
			if !up {
				return false, errors.New("not admitted: the other end closed after the login")
			}
			return up, err
		}
		at := a.now()
		frame.Op, frame.Box = "", nil
		if json.Unmarshal(data, &frame) != nil {
			continue
		}
		switch frame.Op {
		case "ready":
			if up {
				continue
			}
			up = true
			a.mu.Lock()
			a.conns[route] = w
			a.events = append(a.events, ChannelEvent{At: at, Route: route, Up: true})
			directUp := a.conns[RouteDirect] != nil
			a.signal()
			a.mu.Unlock()
			go a.ping(w, done)
			// The JetKVM syncs by itself on its own socket; through the
			// relay alone the rig has to ask.
			if route == RouteRelay && !directUp {
				_ = a.sendOn(w, map[string]any{"op": "sync"})
			}
		case "box":
			if up {
				a.receive(route, at, frame.Box, len(data))
			}
		}
		// A socket silent for 45 s is taken for dead (pings get pongs).
		_ = c.SetReadDeadline(time.Now().Add(45 * time.Second))
	}
}

func (a *Approver) ping(w *conn, done <-chan struct{}) {
	t := time.NewTicker(20 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-t.C:
			if w.write(map[string]string{"op": "ping"}) != nil {
				return
			}
		case <-done:
			return
		}
	}
}

func (a *Approver) sendOn(w *conn, msg any) error {
	data, err := json.Marshal(msg)
	if err != nil {
		return err
	}
	box, err := wire.SealBox(a.id.Broker.Seal, data)
	if err != nil {
		return err
	}
	return w.write(map[string]any{"op": "box", "box": wire.Bytes(box)})
}

// send seals msg to the broker and sends it on the direct channel when it
// is up, else through the relay (as the Mac app does).
func (a *Approver) send(msg any) (Route, error) {
	a.mu.Lock()
	direct, relay := a.conns[RouteDirect], a.conns[RouteRelay]
	a.mu.Unlock()
	if direct != nil {
		if err := a.sendOn(direct, msg); err == nil {
			return RouteDirect, nil
		} else if relay == nil {
			return "", err
		}
	}
	if relay != nil {
		return RouteRelay, a.sendOn(relay, msg)
	}
	return "", errors.New("no channel to the JetKVM is up")
}

func (a *Approver) problem(format string, args ...any) {
	if len(a.problems) < 50 {
		a.problems = append(a.problems, a.now().Format("15:04:05.000 ")+fmt.Sprintf(format, args...))
	}
}

type boxMsg struct {
	Op      string         `json:"op"`
	Roster  *wire.Envelope `json:"roster"`
	Request *wire.Envelope `json:"request"`
	Screen  *wire.Envelope `json:"screen"`
	JPEG    wire.Bytes     `json:"jpeg"`
	ID      string         `json:"id"`
	State   string         `json:"state"`
	By      string         `json:"by"`
	Note    string         `json:"note"`
}

// receive opens a box from the broker and records what it carries.
func (a *Approver) receive(route Route, at time.Time, box []byte, frameBytes int) {
	data, err := a.id.seal.OpenBox(box)
	a.mu.Lock()
	defer a.mu.Unlock()
	defer a.signal()
	if err != nil {
		a.problem("%s: a box didn't open (%d bytes)", route, len(box))
		return
	}
	var m boxMsg
	if err := json.Unmarshal(data, &m); err != nil {
		a.problem("%s: a box held no message", route)
		return
	}
	switch m.Op {
	case "roster":
		next, err := a.id.acceptRoster(m.Roster)
		if errors.Is(err, wire.ErrRosterStale) {
			return
		}
		if err != nil {
			a.problem("%s: roster refused: %v", route, err)
			return
		}
		a.roster = next
		a.removed = next.Approver(a.id.ID()) == nil
		if a.dir != "" {
			if err := a.id.Save(a.dir); err != nil {
				a.problem("saving the roster: %v", err)
			}
		}
	case "request":
		if a.roster == nil || m.Request == nil {
			return
		}
		v, err := wire.VerifyRequest(a.roster, m.Request, at)
		if err != nil {
			a.problem("%s: request refused: %v", route, err)
			return
		}
		r := a.requests[v.Ask.ID]
		if r == nil {
			r = &Request{Ask: v.Ask, Code: wire.Code(v.AskDigest), Received: map[Route]time.Time{}, First: at,
				env: m.Request, verified: v}
			a.requests[v.Ask.ID] = r
			a.order = append(a.order, r)
		}
		if _, seen := r.Received[route]; !seen {
			r.Received[route] = at
		}
	case "screen":
		if a.roster == nil || m.Screen == nil {
			return
		}
		s, err := wire.VerifyScreen(a.roster, m.Screen, m.JPEG)
		if err != nil {
			a.problem("%s: screen refused: %v (%d bytes of JPEG, a frame of %d)", route, err, len(m.JPEG), frameBytes)
			return
		}
		if r := a.requests[s.Request]; r != nil && r.Picture == nil {
			r.Picture = &Picture{At: at, Route: route, Taken: s.Taken, JPEG: m.JPEG, FrameBytes: frameBytes}
		}
	case "status":
		if r := a.requests[m.ID]; r != nil {
			r.Statuses = append(r.Statuses, Status{At: at, Route: route, State: m.State, By: m.By, Note: m.Note})
		}
	}
}

// Roster is the roster the rig holds; admitted reports whether it lists
// the rig, owner whether as an owner (it never should).
func (a *Approver) Roster() (roster *wire.Roster, admitted, owner bool) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.roster == nil {
		return nil, false, false
	}
	me := a.id.ID()
	return a.roster, a.roster.Approver(me) != nil, a.roster.IsOwner(me)
}

// Up reports which routes are connected.
func (a *Approver) Up() map[Route]bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	up := map[Route]bool{}
	for r := range a.conns {
		up[r] = true
	}
	return up
}

// WaitUp waits until a route is connected.
func (a *Approver) WaitUp(ctx context.Context, timeout time.Duration) bool {
	return a.wait(ctx, timeout, func() bool { return len(a.conns) > 0 })
}

// WaitAdmitted waits until a roster lists the rig.
func (a *Approver) WaitAdmitted(ctx context.Context, timeout time.Duration) bool {
	return a.wait(ctx, timeout, func() bool { return a.roster != nil && a.roster.Approver(a.id.ID()) != nil })
}

// Events are the routes' ups and downs so far.
func (a *Approver) Events() []ChannelEvent {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]ChannelEvent(nil), a.events...)
}

// Problems are messages the rig couldn't use (a box that didn't open, a
// request that didn't verify).
func (a *Approver) Problems() []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]string(nil), a.problems...)
}

// LastError is why a route is down ("" when it is up or never tried).
func (a *Approver) LastError(route Route) string {
	a.mu.Lock()
	defer a.mu.Unlock()
	if note := a.lastNote(route); !strings.HasPrefix(note, "\x00") {
		return note
	}
	return ""
}

// Claim waits for a request that match accepts and no scenario has taken,
// and takes it. match runs under the approver's lock.
func (a *Approver) Claim(ctx context.Context, timeout time.Duration, match func(*Request) bool) *Request {
	var found *Request
	a.wait(ctx, timeout, func() bool {
		for _, r := range a.order {
			if !r.Claimed && match(r) {
				r.Claimed = true
				found = r
				return true
			}
		}
		return false
	})
	return found
}

// WaitPicture waits for the request's picture of the screen.
func (a *Approver) WaitPicture(ctx context.Context, r *Request, timeout time.Duration) bool {
	return a.wait(ctx, timeout, func() bool { return r.Picture != nil || final(r) != nil })
}

// Final states of a request.
var finalStates = map[string]bool{"denied": true, "done": true, "failed": true, "expired": true, "cancelled": true}

func final(r *Request) *Status {
	for i := range r.Statuses {
		if finalStates[r.Statuses[i].State] {
			return &r.Statuses[i]
		}
	}
	return nil
}

// WaitFinal waits until the broker reports how the request ended.
func (a *Approver) WaitFinal(ctx context.Context, r *Request, timeout time.Duration) *Status {
	var s *Status
	a.wait(ctx, timeout, func() bool {
		s = final(r)
		return s != nil
	})
	if s == nil {
		return nil
	}
	copied := *s
	return &copied
}

// Snapshot copies a request's record (the engine reads it while boxes
// still come in).
func (a *Approver) Snapshot(r *Request) Request {
	a.mu.Lock()
	defer a.mu.Unlock()
	c := *r
	c.Received = map[Route]time.Time{}
	for k, v := range r.Received {
		c.Received[k] = v
	}
	c.Statuses = append([]Status(nil), r.Statuses...)
	return c
}

// Unclaimed are the requests no scenario took: other people's, which the
// rig never answers.
func (a *Approver) Unclaimed() []Request {
	open := a.unclaimed()
	out := make([]Request, 0, len(open))
	for _, r := range open {
		out = append(out, a.Snapshot(r))
	}
	return out
}

func (a *Approver) unclaimed() []*Request {
	a.mu.Lock()
	defer a.mu.Unlock()
	var open []*Request
	for _, r := range a.order {
		if !r.Claimed {
			open = append(open, r)
		}
	}
	return open
}

// Answer is what the rig decides.
type Answer struct {
	Approve bool
	Grant   bool
	// Secret is typed by the JetKVM: only ever the rig's wrong password.
	Secret string
}

// Decide signs and sends the rig's decision for a request it claimed.
func (a *Approver) Decide(r *Request, ans Answer) error {
	a.mu.Lock()
	claimed, sent := r.Claimed, r.Sent != nil
	a.mu.Unlock()
	switch {
	case !claimed:
		return errors.New("the rig answers only requests its own triggers raised")
	case sent:
		return errors.New("the request has a decision already")
	}
	now := a.now()
	d := wire.Decision{V: 1, Request: r.env.DigestHex(), Ask: r.verified.Request.Ask.DigestHex(), Decision: wire.Deny,
		Approver: a.id.ID(), Issued: now.Unix()}
	// No to anything needs no presence: the transport key signs it.
	key := a.id.transport
	record := &Sent{Decision: wire.Deny}
	if ans.Approve {
		d.Decision, key, record.Decision = wire.Approve, a.id.presence, wire.Approve
		if ans.Grant {
			d.Grant, record.Grant = wire.MaxGrant, wire.MaxGrant
		}
		if ans.Secret != "" {
			box, err := wire.SealSecret(r.verified.Request.Seal, r.verified.RequestDigest, wire.PadSecret([]byte(ans.Secret)))
			if err != nil {
				return err
			}
			d.Secret, record.Secret = box, "wrong password"
		}
	}
	env, err := wire.Sign(key, "decision", d)
	if err != nil {
		return err
	}
	record.At = a.now()
	route, err := a.send(map[string]any{"op": "decision", "decision": env})
	if err != nil {
		return err
	}
	record.Route = route
	a.mu.Lock()
	r.Sent = record
	a.mu.Unlock()
	return nil
}

// Unlock asks the target to raise an unlock request naming the rig.
func (a *Approver) Unlock(target string) error {
	env, err := wire.Sign(a.id.transport, "unlock", wire.UnlockRequest{V: 1, Broker: a.id.Broker.ID, Target: target,
		Approver: a.id.ID(), Nonce: wire.Nonce(32), Issued: a.now().Unix()})
	if err != nil {
		return err
	}
	_, err = a.send(map[string]any{"op": "unlock", "unlock": env})
	return err
}

// Sync asks the broker for the roster and the open requests.
func (a *Approver) Sync() error {
	_, err := a.send(map[string]any{"op": "sync"})
	return err
}

// ID is the rig's approver id.
func (a *Approver) ID() string { return a.id.ID() }
