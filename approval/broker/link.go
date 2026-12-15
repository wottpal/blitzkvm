package broker

import (
	"bufio"
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"runtime"
	"sync"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// linkConn is the target daemon's connection over the host link.
type linkConn struct {
	rw     io.ReadWriteCloser
	target string
	out    chan []byte
	done   chan struct{}
	once   sync.Once
	logf   func(format string, args ...any)
	// unknown ops this connection sent, each logged once (read loop only).
	unknown map[string]bool
}

// send queues one message for the daemon; false when the link is gone or
// doesn't take it.
func (l *linkConn) send(msg any) bool {
	data, err := json.Marshal(msg)
	if err != nil {
		return false
	}
	select {
	case l.out <- append(data, '\n'):
		return true
	case <-l.done:
		return false
	default:
		l.logf("approvals: target %s: its link didn't take %d messages; closed", l.target, cap(l.out))
		l.close() // a daemon that doesn't read loses its link
		return false
	}
}

// sendFirst sends a message that must be on its way before the caller seals
// boxes for the approvers: on the JetKVM's one core the link's writer runs
// only once this goroutine lets it, which would be after the seals.
func (l *linkConn) sendFirst(msg any) bool {
	ok := l.send(msg)
	runtime.Gosched()
	return ok
}

func (l *linkConn) close() {
	l.once.Do(func() {
		close(l.done)
		_ = l.rw.Close()
	})
}

// flushAndClose closes once what was sent before is written.
func (l *linkConn) flushAndClose() {
	select {
	case l.out <- nil:
		select {
		case <-l.done:
		case <-time.After(5 * time.Second):
			l.close()
		}
	case <-l.done:
	}
}

func (l *linkConn) writer() {
	for {
		select {
		case data := <-l.out:
			if data == nil { // flushAndClose
				l.close()
				return
			}
			if _, err := l.rw.Write(data); err != nil {
				select {
				case <-l.done: // closed on purpose
				default:
					l.logf("approvals: the target's link: write failed: %v", err)
				}
				l.close()
				return
			}
		case <-l.done:
			return
		}
	}
}

type deadliner interface{ SetReadDeadline(time.Time) error }

type linkMsg struct {
	Op     string         `json:"op"`
	Auth   *wire.Envelope `json:"auth"`
	Roster *wire.Envelope `json:"roster"`
	Ask    *wire.Envelope `json:"ask"`
	ID     string         `json:"id"`
	Seq    int            `json:"seq"`
	Step   *wire.Step     `json:"step"`
	OK     bool           `json:"ok"`
	Note   string         `json:"note"`
}

// refusal is why the broker rejects an ask: a code the daemon can act on
// (PROTOCOL.md lists them) and a reason for people.
type refusal struct{ code, reason string }

func (r *refusal) Error() string { return r.reason }

func refuse(code, format string, args ...any) error {
	return &refusal{code, fmt.Sprintf(format, args...)}
}

// ServeLink serves the target daemon on one host-link connection until it
// closes. A newer authenticated connection replaces an older one.
func (b *Broker) ServeLink(ctx context.Context, rw io.ReadWriteCloser) {
	l := &linkConn{rw: rw, out: make(chan []byte, 64), done: make(chan struct{}), logf: b.cfg.Logf, unknown: map[string]bool{}}
	defer l.close()
	go l.writer()
	go func() {
		select {
		case <-ctx.Done():
			l.close()
		case <-l.done:
		}
	}()
	scanner := bufio.NewScanner(rw)
	scanner.Buffer(make([]byte, 4096), maxMessage)
	read := func(timeout time.Duration) (*linkMsg, error) {
		if d, ok := rw.(deadliner); ok {
			_ = d.SetReadDeadline(time.Now().Add(timeout))
		}
		if !scanner.Scan() {
			if err := scanner.Err(); err != nil {
				return nil, err
			}
			return nil, io.EOF
		}
		var m linkMsg
		if err := json.Unmarshal(scanner.Bytes(), &m); err != nil {
			return nil, fmt.Errorf("link message: %w", err)
		}
		return &m, nil
	}

	nonce := wire.Nonce(32)
	l.send(map[string]any{"op": "hello", "broker": b.ID(), "nonce": wire.Bytes(nonce)})
	// A connection that doesn't authenticate at once gives its slot back.
	m, err := read(authTimeout)
	if err != nil || m.Op != "auth" {
		return
	}
	target, err := b.checkLinkAuth(m.Auth, nonce)
	if err != nil {
		b.cfg.Logf("approvals: link auth refused: %v", err)
		l.send(map[string]any{"op": "rejected", "reason": err.Error()})
		l.flushAndClose()
		return
	}
	l.target = target
	b.mu.Lock()
	old := b.link
	b.link = l
	roster := b.rosterEnv
	b.mu.Unlock()
	if old != nil {
		old.close()
	}
	b.cfg.Logf("approvals: target %s connected", target)
	l.send(map[string]any{"op": "ready", "roster": roster})
	defer func() {
		b.mu.Lock()
		if b.link == l {
			b.link = nil
		}
		b.mu.Unlock()
		b.linkGone(l)
	}()

	go func() {
		t := time.NewTicker(pingEvery)
		defer t.Stop()
		for {
			select {
			case <-t.C:
				l.send(map[string]string{"op": "ping"})
			case <-l.done:
				return
			}
		}
	}()
	for {
		m, err := read(idleTimeout)
		if err != nil {
			b.cfg.Logf("approvals: target %s disconnected: %v", target, err)
			return
		}
		b.handleLink(ctx, l, m)
	}
}

func (b *Broker) checkLinkAuth(env *wire.Envelope, nonce []byte) (string, error) {
	b.mu.Lock()
	roster := b.roster
	b.mu.Unlock()
	if roster == nil {
		return "", errors.New("approvals aren't enabled")
	}
	if env == nil {
		return "", errors.New("no auth")
	}
	var peek wire.LinkAuth
	if err := env.Peek(&peek); err != nil {
		return "", err
	}
	target := roster.Target(peek.Target)
	if target == nil {
		return "", errors.New("unknown target")
	}
	var auth wire.LinkAuth
	if err := env.Verify("link", target.Key, &auth); err != nil {
		return "", err
	}
	if auth.V != 1 || auth.Broker != b.ID() || subtle.ConstantTimeCompare(auth.Nonce, nonce) != 1 {
		return "", errors.New("link auth for another hello")
	}
	return target.ID, nil
}

func (b *Broker) handleLink(ctx context.Context, l *linkConn, m *linkMsg) {
	switch m.Op {
	case "ping":
		l.send(map[string]string{"op": "pong"})
	case "pong":
	case "roster":
		if err := b.acceptRoster(m.Roster); err != nil && !errors.Is(err, wire.ErrRosterStale) {
			b.cfg.Logf("approvals: roster from the target refused: %v", err)
		}
	case "ask":
		p, req, err := b.takeAsk(l, m.Ask)
		if err != nil {
			b.rejectAsk(l, m.Ask, err)
			return
		}
		// The daemon first: it checks the decision against this request, and
		// each approver's copy costs the JetKVM's one core an HPKE seal.
		l.sendFirst(map[string]any{"op": "request", "request": req})
		b.offer(p)
	case "cancel":
		b.end(m.ID, l.target, "cancelled", "", false)
	case "done":
		state := "done"
		if !m.OK {
			state = "failed"
		}
		b.end(m.ID, l.target, state, m.Note, false)
	case "step":
		// Off the read loop, so an abort can stop a step mid-way.
		go func(m *linkMsg) {
			started := time.Now()
			typed, err := b.step(ctx, l.target, m.ID, m.Step)
			b.traceStep(l.target, m, typed, err, since(started))
			reply := map[string]any{"op": "stepped", "id": m.ID, "seq": m.Seq, "ok": err == nil}
			if m.Step != nil && m.Step.Secret != nil {
				reply["typed"] = typed
			}
			if err != nil {
				reply["error"] = err.Error()
			}
			l.send(reply)
		}(m)
	case "abort":
		b.abort(l.target, m.ID)
	default:
		// Ignored, for later versions; said once per connection.
		if !l.unknown[m.Op] && len(l.unknown) < 8 {
			l.unknown[m.Op] = true
			b.cfg.Logf("approvals: target %s sent an op this broker doesn't know (%q); ignored", l.target, clip(m.Op, 32))
		}
	}
}

// rejectAsk tells the daemon why its ask wasn't taken, and the log.
func (b *Broker) rejectAsk(l *linkConn, env *wire.Envelope, err error) {
	// Unverified: only to name the ask in the answer and in the log.
	var peek wire.Ask
	if env != nil {
		_ = env.Peek(&peek)
	}
	kind := "?"
	if peek.Kind == wire.KindSudo || peek.Kind == wire.KindConfirm || wire.Typing(peek.Kind) {
		kind = peek.Kind
	}
	code := "invalid"
	var r *refusal
	if errors.As(err, &r) {
		code = r.code
	} else if errors.Is(err, wire.ErrExpired) {
		code = "expired"
	}
	reason := clip(err.Error(), noteSize)
	line := Event{Kind: kind, State: "rejected", Step: "rejected", Note: reason,
		Detail: fmt.Sprintf("kind=%s target=%s code=%s reason=%q", kind, l.target, code, reason)}
	if id := logID(peek.ID); len(id) == 32 {
		line.ID = id
	}
	b.trace(line)
	l.send(map[string]any{"op": "rejected", "id": peek.ID, "reason": err.Error(), "code": code})
}

// takeAsk turns a daemon's ask into a signed request; offer sends it out.
func (b *Broker) takeAsk(l *linkConn, env *wire.Envelope) (*pending, *wire.Envelope, error) {
	target := l.target
	if !b.cfg.Synced() {
		return nil, nil, refuse("clock", "the JetKVM's clock isn't set yet")
	}
	now := b.cfg.Now()
	b.mu.Lock()
	roster := b.roster
	b.mu.Unlock()
	if roster == nil {
		return nil, nil, refuse("off", "approvals aren't enabled")
	}
	t := roster.Target(target)
	if t == nil || env == nil {
		return nil, nil, refuse("target", "unknown target")
	}
	var ask wire.Ask
	if err := env.Verify("ask", t.Key, &ask); err != nil {
		return nil, nil, err
	}
	if ask.Target != target {
		return nil, nil, refuse("target", "ask for another target")
	}
	// Its fields first (a zero time skips expiry), then the clocks, then
	// expiry: an ask from a clock a minute behind looks expired here, and
	// "skew" tells the daemon what to fix.
	if err := ask.Check(time.Time{}); err != nil {
		return nil, nil, err
	}
	// The ask was signed a moment ago, so its issued time is the target's
	// clock. The target checks every decision against that clock: with the
	// two a minute apart no approver's decision can pass both checks.
	skew := ask.Issued - now.Unix()
	if limit := int64(wire.ClockSkew / time.Second); skew > limit {
		return nil, nil, refuse("skew", "ask from the future: the computer's clock is %d s ahead of the JetKVM's", skew)
	} else if skew < -limit {
		return nil, nil, refuse("skew", "the computer's clock is %d s behind the JetKVM's", -skew)
	}
	if err := ask.Check(now); err != nil {
		return nil, nil, err
	}
	seal, err := wire.NewSealKey()
	if err != nil {
		return nil, nil, refuse("internal", "%v", err)
	}
	reqEnv, err := wire.Sign(b.key, "request", wire.Request{V: 1, Ask: env, Seal: seal.Public(),
		Issued: now.Unix(), Expires: ask.Expires})
	if err != nil {
		return nil, nil, refuse("internal", "%v", err)
	}
	verified, err := wire.VerifyRequest(roster, reqEnv, now)
	if err != nil {
		return nil, nil, err
	}

	b.mu.Lock()
	if _, dup := b.pending[ask.ID]; dup {
		b.mu.Unlock()
		return nil, nil, refuse("duplicate", "duplicate ask")
	}
	open := 0
	for _, p := range b.pending {
		if p.state == "pending" || p.state == "approved" {
			open++
		}
	}
	recent := b.asks[:0]
	for _, at := range b.asks {
		if now.Sub(at) < time.Minute {
			recent = append(recent, at)
		}
	}
	b.asks = recent
	switch {
	case open >= maxPending:
		b.mu.Unlock()
		return nil, nil, refuse("busy", "too many requests: %d are open", open)
	case len(b.asks) >= asksPerMinute:
		b.mu.Unlock()
		return nil, nil, refuse("busy", "too many requests: %d in the last minute", len(b.asks))
	}
	b.asks = append(b.asks, now)
	p := &pending{link: l, verified: verified, env: reqEnv, sealKey: seal, state: "pending", pushed: now, asked: now, skew: skew}
	b.pending[ask.ID] = p
	if ask.Kind == wire.KindUnlock && roster.Approver(ask.RequestedBy) != nil {
		// The target took this approver's unlock request: its next one waits.
		b.lastUnlock[ask.RequestedBy] = now
	}
	line := p.event("ask", "kind=%s target=%s secret=%s expires=%ds", ask.Kind, target, ask.Secret, ask.Expires-now.Unix())
	line.Title = ask.Title
	if skew <= -2 || skew >= 2 {
		line.Detail += fmt.Sprintf(" clock=%+ds", skew)
	}
	b.mu.Unlock()
	b.trace(line)
	return p, reqEnv, nil
}

// offer sends a new request to every approver, then takes its screen.
func (b *Broker) offer(p *pending) {
	started := time.Now()
	id := p.verified.Ask.ID
	b.mu.Lock()
	var ids []string
	if b.roster != nil {
		for _, a := range b.roster.Approvers {
			ids = append(ids, a.ID)
		}
	}
	line := p.event("offered", "approvers=")
	b.mu.Unlock()
	var sent tally
	for _, a := range ids {
		sent.add(b.deliver(a, map[string]any{"op": "request", "request": p.env}, &push{collapse: id}, true))
	}
	line.Ms = since(started)
	line.Detail += fmt.Sprintf("%s in %dms", sent, line.Ms)
	b.trace(line)
	go b.takeScreen(id, p.verified.Ask.Kind)
}

// end ends a request: on the daemon's word (cancel, done), or on the
// broker's own (self) once an approved ask needs nothing more.
func (b *Broker) end(id, target, state, note string, self bool) {
	b.mu.Lock()
	p := b.pending[id]
	switch {
	case p == nil || p.verified.Ask.Target != target:
		b.mu.Unlock()
		b.cfg.Logf("approvals: req %s %s from the target ignored: it has no such request", logID(id), state)
		return
	case p.state == "done" && p.selfDone && !self:
		// The target speaks for an ask the broker called done when it passed
		// the decision on. A daemon that took the decision has no such ask
		// any more and says nothing (or "done"); one that fails or withdraws
		// it now never took the decision (its own checks refused it).
		p.selfDone = false
		if state == "done" {
			line := p.event("confirmed", "by the target")
			b.mu.Unlock()
			b.trace(line)
			return
		}
		if note == "" {
			note = "the target didn't take the decision: it withdrew the request later"
		}
		p.state, p.ended = "failed", b.cfg.Now()
		line := p.endEvent(note)
		line.Detail += " (was done)"
		b.mu.Unlock()
		b.trace(line)
		p.notify.Lock()
		b.status(id, map[string]any{"op": "status", "id": id, "state": "failed", "note": note})
		p.notify.Unlock()
		return
	case p.state != "pending" && p.state != "approved":
		line := p.event("ignored", "%s from the target: the request is already %s", state, p.state)
		b.mu.Unlock()
		if !self { // the target was faster than the broker's own word
			b.trace(line)
		}
		return
	}
	if state == "done" && p.state != "approved" {
		state = "failed"
	}
	p.state, p.ended, p.selfDone = state, b.cfg.Now(), self && state == "done"
	wipe(p.secret)
	p.secret = nil
	b.stopLocked(p)
	line := p.endEvent(note)
	b.mu.Unlock()
	b.applyHold()
	b.trace(line)
	p.notify.Lock() // after the decision's status, when that is still going out
	b.status(id, map[string]any{"op": "status", "id": id, "state": state, "note": note})
	p.notify.Unlock()
}

// Errors of secret and erase steps: fixed texts, since a count of strokes or
// characters (or a time) would tell the secret's length. They go to the
// daemon, which may put them in its note, and to the log.
var (
	errTypingStopped = errors.New("typing stopped")
	errKeyboard      = errors.New("the keyboard failed while typing")
)

// typingError is what a secret or erase step's HID error may say.
func typingError(ctx context.Context) error {
	if ctx.Err() != nil {
		return errTypingStopped
	}
	return errKeyboard
}

// traceStep adds a step's line to its request's timeline: what kind of step
// (a click's place, a count of keys, never which), how it went and how long
// it took. A secret or erase step says only ok, partial (a secret) or
// failed: its count or time would tell the secret's length.
func (b *Broker) traceStep(target string, m *linkMsg, typed int, err error, ms int64) {
	what, secret := "nothing", false
	if s := m.Step; s != nil {
		switch {
		case s.Click != nil:
			what = fmt.Sprintf("click x=%.4f y=%.4f", s.Click.X, s.Click.Y)
		case s.Secret != nil:
			what, secret = "secret", true
		case len(s.Keys) > 0:
			what = fmt.Sprintf("keys n=%d", len(s.Keys))
		case s.Erase > 0:
			what, secret = "erase", true
		}
	}
	result := "ok"
	switch {
	case err != nil && secret && typed > 0:
		result = fmt.Sprintf("partial error=%q", clip(err.Error(), noteSize))
	case err != nil:
		result = fmt.Sprintf("failed error=%q", clip(err.Error(), noteSize))
	}
	line := Event{Step: "step"}
	if id := logID(m.ID); len(id) == 32 {
		line.ID = id
	}
	b.mu.Lock()
	if p := b.pending[m.ID]; p != nil && p.verified.Ask.Target == target {
		line = p.event("step", "")
	}
	b.mu.Unlock()
	line.Detail = fmt.Sprintf("seq=%d %s %s", m.Seq, what, result)
	if !secret {
		line.Ms = ms
		line.Detail += fmt.Sprintf(" in %dms", ms)
	}
	b.trace(line)
}

// linkGone fails what this connection was still driving (not what a newer
// connection of the same daemon asked meanwhile).
func (b *Broker) linkGone(l *linkConn) {
	b.mu.Lock()
	var ids []string
	for id, p := range b.pending {
		if p.link == l && (p.state == "pending" || p.state == "approved") {
			ids = append(ids, id)
			if p.stepCancel != nil {
				p.stepCancel()
			}
		}
	}
	b.mu.Unlock()
	for _, id := range ids {
		b.end(id, l.target, "cancelled", "the target disconnected", false)
	}
}

// abort stops the step running for a request at once (between characters).
func (b *Broker) abort(target, id string) {
	b.mu.Lock()
	p := b.pending[id]
	if p == nil || p.verified.Ask.Target != target {
		b.mu.Unlock()
		b.cfg.Logf("approvals: req %s abort from the target ignored: it has no such request", logID(id))
		return
	}
	line := p.event("abort", "no step was running")
	if p.stepCancel != nil {
		p.stepCancel()
		line.Detail = "the running step stops"
	}
	b.mu.Unlock()
	b.trace(line)
}

// step presses what the daemon asks for, for an approved screen ask; for a
// secret it returns how many characters it typed.
func (b *Broker) step(ctx context.Context, target, id string, s *wire.Step) (int, error) {
	if s == nil {
		return 0, errors.New("no step")
	}
	actions := 0
	for _, set := range []bool{s.Click != nil, s.Secret != nil, len(s.Keys) > 0, s.Erase > 0} {
		if set {
			actions++
		}
	}
	if actions != 1 {
		return 0, errors.New("a step does exactly one thing")
	}
	b.mu.Lock()
	p := b.pending[id]
	switch {
	case p == nil || p.verified.Ask.Target != target:
		b.mu.Unlock()
		return 0, errors.New("unknown request")
	case b.roster == nil || b.roster.Target(target) == nil:
		b.mu.Unlock()
		return 0, errors.New("the target left the roster")
	case p.state != "approved" || !wire.Typing(p.verified.Ask.Kind):
		b.mu.Unlock()
		return 0, errors.New("the request isn't approved for screen steps")
	case b.cfg.Now().Sub(p.decided) > stepWindow:
		b.mu.Unlock()
		return 0, errors.New("the approval is too old for screen steps")
	}
	var secret []byte
	if s.Secret != nil {
		if p.secretSet {
			b.mu.Unlock()
			return 0, errors.New("the secret was typed already")
		}
		if p.secret == nil {
			b.mu.Unlock()
			return 0, errors.New("the approval carries no secret")
		}
		// Consume even on a bad map. A retry could probe the secret's characters.
		secret, p.secret, p.secretSet = p.secret, nil, true
	}
	// Abortable from here on, also while it waits for another step.
	stepCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	p.stepCancel = cancel
	b.mu.Unlock()
	defer wipe(secret)
	defer func() {
		b.mu.Lock()
		p.stepCancel = nil
		b.mu.Unlock()
	}()
	select {
	case b.typing <- struct{}{}:
	case <-stepCtx.Done():
		return 0, errors.New("stopped before it started")
	}
	defer func() { <-b.typing }()
	// The request may have ended (cancelled, expired, failed) while this
	// step waited its turn.
	b.mu.Lock()
	live := b.pending[id] == p && p.state == "approved" && b.cfg.Now().Sub(p.decided) <= stepWindow
	b.mu.Unlock()
	if !live || stepCtx.Err() != nil {
		return 0, errors.New("the request ended before its step")
	}
	switch {
	case s.Click != nil:
		if s.Click.X < 0 || s.Click.X > 1 || s.Click.Y < 0 || s.Click.Y > 1 {
			return 0, errors.New("click outside the display")
		}
		return 0, b.cfg.HID.Click(stepCtx, s.Click.X, s.Click.Y)
	case s.Secret != nil:
		// Character by character from the bytes (which are wiped), never
		// the whole secret as a string.
		if _, err := s.Secret.Check(secret); err != nil {
			return 0, err
		}
		// typed counts whole characters for the daemon's erase; it travels
		// in the step's reply only, never in an error or the log.
		typed := 0
		for rest := secret; len(rest) > 0; typed++ {
			strokes, size := s.Secret.Next(rest)
			if stepCtx.Err() != nil {
				return typed, errTypingStopped
			}
			if err := b.cfg.HID.Type(stepCtx, strokes); err != nil {
				return typed, typingError(stepCtx)
			}
			rest = rest[size:]
		}
		return typed, nil
	case len(s.Keys) > 0:
		if err := wire.CheckKeys(s.Keys); err != nil {
			return 0, err
		}
		return 0, b.cfg.HID.Type(stepCtx, s.Keys)
	case s.Erase > 0:
		if s.Erase > 256 {
			return 0, errors.New("erase too long")
		}
		strokes := make([]wire.Stroke, s.Erase)
		for i := range strokes {
			strokes[i] = wire.Stroke{0x2A, 0}
		}
		if err := b.cfg.HID.Type(stepCtx, strokes); err != nil {
			return 0, typingError(stepCtx) // the HID's error may count strokes
		}
		return 0, nil
	}
	return 0, errors.New("empty step")
}
