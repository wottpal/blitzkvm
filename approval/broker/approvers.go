package broker

import (
	"context"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"sync"
	"sync/atomic"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// approverConn is an approver's direct WebSocket.
type approverConn struct {
	c    Conn
	out  chan []byte
	done chan struct{}
	once sync.Once
	logf func(format string, args ...any)
	// id is the approver once it authenticated; heard is when it last sent
	// anything, by the broker's clock with its monotonic reading: a wall
	// clock that steps back (a time sync) mustn't make a dead socket fresh.
	id    atomic.Value
	heard atomic.Pointer[time.Time]
}

func (a *approverConn) send(msg any) bool {
	data, err := json.Marshal(msg)
	if err != nil {
		return false
	}
	return a.sendRaw(data)
}

// sendRaw queues one message; false when the socket is gone or doesn't
// take it.
func (a *approverConn) sendRaw(data []byte) bool {
	select {
	case a.out <- data:
		return true
	case <-a.done:
		return false
	default:
		a.logf("approvals: approver %s: its direct socket didn't take %d messages; closed", a.name(), cap(a.out))
		go a.close() // an approver that doesn't read loses its socket; closing may wait on it
		return false
	}
}

func (a *approverConn) name() string {
	if id, _ := a.id.Load().(string); id != "" {
		return id
	}
	return "(not authenticated)"
}

func (a *approverConn) lastHeard() time.Time {
	if t := a.heard.Load(); t != nil {
		return *t
	}
	return time.Time{}
}

func (a *approverConn) markHeard(t time.Time) { a.heard.Store(&t) }

func (a *approverConn) close() {
	a.once.Do(func() {
		close(a.done)
		_ = a.c.Close()
	})
}

func (a *approverConn) writer(ctx context.Context) {
	for {
		select {
		case data := <-a.out:
			if err := a.c.Write(ctx, data); err != nil {
				select {
				case <-a.done: // closed on purpose
				default:
					a.logf("approvals: approver %s: write to its direct socket failed: %v", a.name(), err)
				}
				a.close()
				return
			}
		case <-a.done:
			return
		}
	}
}

type frame struct {
	Op   string         `json:"op"`
	Auth *wire.Envelope `json:"auth"`
	Box  wire.Bytes     `json:"box"`
}

// approverMsg is what a box carries from an approver.
type approverMsg struct {
	Op       string         `json:"op"`
	Decision *wire.Envelope `json:"decision"`
	Roster   *wire.Envelope `json:"roster"`
	Pairing  *wire.Envelope `json:"pairing"`
	Enroll   *wire.Envelope `json:"enroll"`
	Unlock   *wire.Envelope `json:"unlock"`
}

// ServeApprover serves one approver's direct WebSocket until it closes.
func (b *Broker) ServeApprover(ctx context.Context, c Conn) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	a := &approverConn{c: c, out: make(chan []byte, 64), done: make(chan struct{}), logf: b.cfg.Logf}
	defer a.close()
	go a.writer(ctx)
	go func() {
		select {
		case <-ctx.Done():
			a.close()
		case <-a.done:
		}
	}()
	nonce := wire.Nonce(32)
	a.send(map[string]any{"op": "hello", "broker": b.ID(), "nonce": wire.Bytes(nonce)})
	timeout := authTimeout // until the hello is answered
	read := func() (*frame, error) {
		readCtx, done := context.WithTimeout(ctx, timeout)
		defer done()
		data, err := c.Read(readCtx)
		if err != nil {
			return nil, err
		}
		if len(data) > maxMessage {
			return nil, errors.New("message too large")
		}
		var f frame
		if err := json.Unmarshal(data, &f); err != nil {
			return nil, err
		}
		return &f, nil
	}
	first, err := read()
	if err != nil {
		return
	}
	if first.Op == "box" {
		// Not an approver (yet): one enrollment, then goodbye.
		b.fromApprover("", first.Box)
		return
	}
	if first.Op != "auth" {
		return
	}
	id, err := b.checkHello(first.Auth, nonce)
	if err != nil {
		b.logQuiet("approver auth refused", "approvals: approver auth refused: %v", err)
		return
	}
	a.id.Store(id)
	a.markHeard(b.cfg.Now())
	b.mu.Lock()
	if b.direct[id] == nil {
		b.direct[id] = map[*approverConn]bool{}
	}
	b.direct[id][a] = true
	b.mu.Unlock()
	timeout = idleTimeout
	a.send(map[string]string{"op": "ready"})
	b.cfg.Logf("approvals: approver %s connected (direct)", id)
	defer func() {
		b.mu.Lock()
		delete(b.direct[id], a)
		if len(b.direct[id]) == 0 {
			delete(b.direct, id)
		}
		b.mu.Unlock()
	}()
	b.sync(id)
	for {
		f, err := read()
		if err != nil {
			b.cfg.Logf("approvals: approver %s disconnected (direct): %v", id, err)
			return
		}
		a.markHeard(b.cfg.Now())
		switch f.Op {
		case "box":
			b.fromApprover(id, f.Box)
		case "ping":
			a.send(map[string]string{"op": "pong"})
		}
	}
}

func (b *Broker) checkHello(env *wire.Envelope, nonce []byte) (string, error) {
	b.mu.Lock()
	roster := b.roster
	b.mu.Unlock()
	if roster == nil {
		return "", errors.New("approvals aren't enabled")
	}
	if env == nil {
		return "", errors.New("no auth")
	}
	var peek wire.HelloAuth
	if err := env.Peek(&peek); err != nil {
		return "", err
	}
	approver := roster.Approver(peek.Approver)
	if approver == nil {
		return "", wire.ErrUnknownApprover
	}
	var auth wire.HelloAuth
	if err := env.Verify("hello", approver.Transport, &auth); err != nil {
		return "", err
	}
	if auth.V != 1 || auth.Broker != b.ID() || subtle.ConstantTimeCompare(auth.Nonce, nonce) != 1 {
		return "", errors.New("auth for another hello")
	}
	return approver.ID, nil
}

// fromApprover opens a box from an approver (id "" for an unauthenticated
// sender, who may only enroll) and acts on it. The id comes from the
// direct connection's handshake or the relay; nothing here trusts it beyond
// routing replies: decisions, rosters and pairings carry their own
// signatures.
func (b *Broker) fromApprover(id string, box []byte) {
	// The id is the relay's word (or ""): only an id's shape reaches the log.
	who := "a new device"
	if id != "" {
		who = logID(id)
	}
	if ok, first := b.allowBox(id); !ok {
		if first { // once per window: a flood mustn't fill the log
			b.cfg.Logf("approvals: boxes from %s dropped: more than its %d in %v", who, boxesPerWindow, boxWindow)
		}
		return
	}
	if id == "" {
		// An enrollment is opened (an HPKE open) only while a pairing is live.
		b.mu.Lock()
		live := len(b.pairings) > 0
		b.mu.Unlock()
		if !live {
			b.logQuiet("box from a new device without a pairing",
				"approvals: box from a new device dropped: no pairing is open")
			return
		}
	}
	data, err := b.seal.OpenBox(box)
	if err != nil {
		// Anyone can send one: a new device, or the relay naming any id.
		b.logQuiet("box that doesn't open", "approvals: box from %s dropped: it doesn't open (%d bytes)", who, len(box))
		return
	}
	var m approverMsg
	if err := json.Unmarshal(data, &m); err != nil {
		b.cfg.Logf("approvals: box from %s dropped: no message in it", who)
		return
	}
	if id == "" {
		if m.Op == "enroll" {
			b.enroll(m.Enroll)
		} else {
			b.cfg.Logf("approvals: box from a new device dropped: it may only enroll")
		}
		return
	}
	b.mu.Lock()
	known := b.roster != nil && b.roster.Approver(id) != nil
	b.mu.Unlock()
	if !known {
		b.cfg.Logf("approvals: box from %s dropped: not an approver (any more)", who)
		return
	}
	switch m.Op {
	case "decision":
		b.decide(id, m.Decision)
	case "roster":
		if err := b.acceptRoster(m.Roster); err != nil && !errors.Is(err, wire.ErrRosterStale) {
			b.cfg.Logf("approvals: roster from %s refused: %v", id, err)
		}
	case "pairing":
		b.pairing(id, m.Pairing)
	case "unlock":
		b.unlock(id, m.Unlock)
	case "sync":
		now := b.cfg.Now()
		b.mu.Lock()
		ok := now.Sub(b.lastSync[id]) >= syncEvery
		if ok {
			b.lastSync[id] = now
		}
		b.mu.Unlock()
		if !ok {
			b.cfg.Logf("approvals: sync from %s skipped: it had one within %v", id, syncEvery)
			return
		}
		b.sync(id)
	}
}

// unlock passes an approver's unlock request on to the target. Forwarded
// only when an approver signed it; the target checks it again against its
// own roster before it asks anyone.
func (b *Broker) unlock(from string, env *wire.Envelope) {
	b.mu.Lock()
	link, roster := b.link, b.roster
	b.mu.Unlock()
	if link == nil || roster == nil || roster.Target(link.target) == nil {
		b.cfg.Logf("approvals: unlock from %s dropped: no target is connected", from)
		return
	}
	now := b.cfg.Now()
	u, err := wire.VerifyUnlock(roster, env, link.target, now)
	if err != nil {
		b.cfg.Logf("approvals: unlock from %s refused: %v", from, err)
		return
	}
	// Each signed request once, and none for 30 s after the target raised an
	// unlock request for this approver, as the target allows: replays cost
	// the link nothing. The 30 s count from the target's ask (takeAsk), not
	// from here: a request the target refused (the screen wasn't locked yet)
	// mustn't make the broker drop the next one.
	b.mu.Lock()
	for n, until := range b.unlocks {
		if now.After(until) {
			delete(b.unlocks, n)
		}
	}
	_, seen := b.unlocks[string(u.Nonce)]
	wait := unlockEvery - now.Sub(b.lastUnlock[u.Approver])
	if !seen && wait <= 0 {
		b.unlocks[string(u.Nonce)] = now.Add(2 * wire.ClockSkew)
	}
	b.mu.Unlock()
	switch {
	case seen:
		b.cfg.Logf("approvals: unlock from %s dropped: a replay", from)
	case wait > 0:
		b.cfg.Logf("approvals: unlock from %s dropped: the target raised its last one %v ago (one every %v)",
			from, (unlockEvery - wait).Round(time.Second), unlockEvery)
	case !link.send(map[string]any{"op": "unlock", "unlock": env}):
		b.cfg.Logf("approvals: unlock from %s dropped: the target's link is gone", from)
	default:
		b.cfg.Logf("approvals: unlock from %s forwarded to target %s", from, link.target)
	}
}

// allowBox counts a box from an approver id ("" for enrollments) against
// its budget, and against the broker's for all. first: the first refusal
// of a window.
func (b *Broker) allowBox(id string) (ok, first bool) {
	now := b.cfg.Now()
	b.mu.Lock()
	defer b.mu.Unlock()
	take := func(key string, limit int) bool {
		w := b.boxes[key]
		if w == nil || now.Sub(w.start) >= boxWindow {
			if len(b.boxes) > 4*wire.MaxApprovers {
				clear(b.boxes)
			}
			w = &window{start: now}
			b.boxes[key] = w
		}
		if w.n >= limit {
			first = !w.dropped
			w.dropped = true
			return false
		}
		w.n++
		return true
	}
	ok = take("\x00all", 4*boxesPerWindow) && take(id, boxesPerWindow)
	return ok, first
}

// sync sends an approver the roster and the open requests.
func (b *Broker) sync(id string) {
	b.mu.Lock()
	roster := b.rosterEnv
	var open []*wire.Envelope
	var screens []map[string]any
	for _, p := range b.pending {
		if p.state == "pending" {
			open = append(open, p.env)
			if p.screen != nil {
				screens = append(screens, p.screen)
			}
		}
	}
	b.mu.Unlock()
	if roster != nil {
		b.deliver(id, map[string]any{"op": "roster", "roster": roster}, nil, false)
	}
	for _, env := range open {
		b.deliver(id, map[string]any{"op": "request", "request": env}, nil, false)
	}
	for _, s := range screens {
		b.deliver(id, s, nil, false)
	}
}

// staleAtTarget reports a decision the target would refuse as stale: it
// checks the decision's time against its own clock, which the ask showed.
func (p *pending) staleAtTarget(d *wire.Decision, now time.Time) error {
	gap := now.Unix() + p.skew - d.Issued
	if gap < 0 {
		gap = -gap
	}
	if gap > int64((wire.ClockSkew+skewSlack)/time.Second) {
		return fmt.Errorf("the target would refuse it: its clock is %+d s from the JetKVM's, %d s from the decision's time", p.skew, gap)
	}
	return nil
}

// decide applies an approver's decision: the first valid one wins. from is
// the approver's id as its connection (or the relay) gave it, for the log.
func (b *Broker) decide(from string, env *wire.Envelope) {
	var peek wire.Decision
	switch {
	case env == nil:
		b.cfg.Logf("approvals: decision from %s dropped: none in the message", from)
		return
	case !b.cfg.Synced():
		b.cfg.Logf("approvals: decision from %s dropped: the JetKVM's clock isn't set", from)
		return
	case env.Peek(&peek) != nil:
		b.cfg.Logf("approvals: decision from %s dropped: its payload doesn't parse", from)
		return
	}
	now := b.cfg.Now()
	b.mu.Lock()
	var p *pending
	for _, candidate := range b.pending {
		if hex.EncodeToString(candidate.verified.RequestDigest[:]) == peek.Request { // no hash per candidate
			p = candidate
			break
		}
	}
	roster := b.roster
	switch {
	case roster == nil:
		b.mu.Unlock()
		b.cfg.Logf("approvals: decision from %s dropped: approvals are off", from)
		return
	case p == nil:
		b.mu.Unlock()
		b.cfg.Logf("approvals: decision from %s dropped: it names no request this broker has (one that ended is kept %v)", from, keepDecided)
		return
	case p.state != "pending":
		line := p.event("decision-ignored", "from=%s reason=%q", from, "the request is already "+p.state)
		b.mu.Unlock()
		b.trace(line)
		return
	}
	refused := func(reason string) {
		line := p.event("decision-refused", "from=%s reason=%q", from, reason)
		b.mu.Unlock()
		b.trace(line)
	}
	d, err := wire.VerifyDecision(roster, p.verified, env, now)
	if err == nil {
		// One the target would refuse stays open for another approver: no
		// approver sees "approved" for a decision the target ignores.
		err = p.staleAtTarget(d, now)
	}
	if err != nil {
		refused(err.Error())
		return
	}
	var secret []byte
	if len(d.Secret) > 0 {
		padded, err := p.sealKey.OpenSecret(d.Secret, p.verified.RequestDigest)
		if err != nil {
			refused("its secret doesn't open")
			return
		}
		secret = append([]byte(nil), wire.UnpadSecret(padded)...)
		wipe(padded)
	}
	p.by, p.decided = d.Approver, now
	typing := wire.Typing(p.verified.Ask.Kind)
	if d.Decision == wire.Approve {
		p.state, p.secret = "approved", secret
		if typing {
			// From the approval until the request ends, only the broker
			// presses keys on the target.
			p.holds = true
			b.holding++
		}
	} else {
		p.state, p.ended = "denied", now
	}
	name := ""
	if a := roster.Approver(d.Approver); a != nil {
		name = clip(a.Name, 40)
	}
	lines := []Event{p.event("decided", "decision=%s by=%s name=%q grant=%d secret=%t after=%dms", d.Decision, d.Approver, name,
		d.Grant, secret != nil, now.Sub(p.asked).Milliseconds())}
	if p.state == "denied" {
		lines = append(lines, p.endEvent(""))
	}
	link := b.link
	id, target, state := p.verified.Ask.ID, p.verified.Ask.Target, p.state
	sent := link != nil && link.target == target && roster.Target(target) != nil
	p.notify.Lock() // the approvers hear of the decision before of what follows it
	b.mu.Unlock()
	b.applyHold()
	// The target first: sudo waits for it, and each approver's status costs
	// the JetKVM's one core an HPKE seal. The line says whether the link took
	// the decision, and is written with auditMu held from before the send,
	// so the target's first step can't write its line before this one.
	b.auditMu.Lock()
	told := false
	switch {
	case !sent:
		lines[0].Detail += " target=gone"
	case link.sendFirst(map[string]any{"op": "decision", "id": id, "decision": env}):
		told = true
		lines[0].Detail += " target=told"
	default:
		lines[0].Detail += " target=lost"
	}
	b.traceLocked(lines...)
	b.auditMu.Unlock()
	// Everyone hears of it (iPhones with the push that ends it), also when
	// the target can't be told.
	b.status(id, map[string]any{"op": "status", "id": id, "state": state, "by": d.Approver}, true)
	p.notify.Unlock()
	if !told {
		if state == "approved" {
			b.end(id, target, "failed", "the target isn't connected", true)
		}
		return
	}
	if state == "approved" && !typing {
		// Nothing to press: the target has what it needs.
		b.end(id, target, "done", "", true)
	}
}

// pairing stores the hash of an owner's one-time pairing token.
func (b *Broker) pairing(from string, env *wire.Envelope) {
	refused := ""
	defer func() {
		if refused != "" {
			b.cfg.Logf("approvals: pairing from %s refused: %s", from, refused)
		}
	}()
	b.mu.Lock()
	defer b.mu.Unlock()
	if env == nil || b.roster == nil {
		refused = "no pairing in the message, or approvals are off"
		return
	}
	owner := b.roster.Approver(env.Key)
	if owner == nil || !b.roster.IsOwner(owner.ID) {
		refused = "not signed by an owner"
		return
	}
	var p wire.Pairing
	if err := env.Verify("pairing", owner.Presence, &p); err != nil || p.V != 1 || len(p.Hash) != 32 {
		refused = "its signature or payload doesn't check out"
		return
	}
	if _, spent := b.used[string(p.Hash)]; spent {
		return // a replayed pairing doesn't bring a used token back (every sync replays the open ones)
	}
	until := time.Unix(p.Expires, 0)
	if max := b.cfg.Now().Add(pairingLifetime); until.After(max) {
		until = max
	}
	b.pairings[string(p.Hash)] = until
	// The relay takes enrollments only for a pairing it was told about.
	if b.relay != nil {
		b.relay.announce(p.Hash, until)
	}
}

// enroll passes a new device's enrollment for a live pairing to the owners
// (once per pairing). The broker can't check its MAC: only the inviting
// owner and the device know the token, so the owner's app checks it before
// it offers to add the device, and the broker can't slip in a device of
// its own.
func (b *Broker) enroll(env *wire.Envelope) {
	var peek, e wire.Enroll
	switch {
	case env == nil:
		b.cfg.Logf("approvals: enrollment dropped: none in the message")
		return
	case env.Peek(&peek) != nil:
		b.cfg.Logf("approvals: enrollment dropped: its payload doesn't parse")
		return
	case env.Verify("enroll", peek.Approver.Presence, &e) != nil || e.V != 1:
		b.cfg.Logf("approvals: enrollment dropped: not signed by the key it brings")
		return
	case e.Approver.ID != wire.KID(e.Approver.Presence):
		b.cfg.Logf("approvals: enrollment dropped: its id isn't its key's")
		return
	}
	b.mu.Lock()
	until, ok := b.pairings[string(e.Pairing)]
	if ok {
		delete(b.pairings, string(e.Pairing)) // one use
		b.used[string(e.Pairing)] = until
	}
	var owners []string
	if b.roster != nil {
		owners = append(owners, b.roster.Owners...)
	}
	b.mu.Unlock()
	if !ok || b.cfg.Now().After(until) {
		b.cfg.Logf("approvals: enrollment for an unknown or expired pairing")
		return
	}
	b.cfg.Logf("approvals: %q (%s) asks to become an approver", e.Approver.Name, e.Approver.Platform)
	for _, id := range owners {
		b.deliver(id, map[string]any{"op": "enrolling", "enroll": env}, &push{collapse: "enroll"}, false)
	}
}
