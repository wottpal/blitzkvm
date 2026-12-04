// Package broker is the approval broker that runs on the JetKVM (firmware
// D20) and in the emulator: it takes asks from the target daemon over the
// host link, offers them to the approvers (directly and through the relay),
// checks their decisions and, for screen asks, presses what the daemon asks
// for. PROTOCOL.md is the contract; this package holds no device code: the
// firmware and the emulator provide the keyboard and pointer (HID), the
// storage and the transports.
package broker

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// HID presses keys and clicks on the target and returns once the device has
// sent the reports. Hold(true) blocks every other input (the session's) from
// the approval of a screen request until Hold(false), when the last such
// request ended: nothing may land between its steps or characters.
type HID interface {
	Click(ctx context.Context, x, y float64) error
	Type(ctx context.Context, strokes []wire.Stroke) error
	Hold(on bool)
}

// Store keeps the broker's files. Load returns os.ErrNotExist for a missing
// file; Save replaces a file atomically.
type Store interface {
	Load(name string) ([]byte, error)
	Save(name string, data []byte) error
	Remove(name string) error
}

// Conn carries one JSON message per Read and Write (a WebSocket).
type Conn interface {
	Read(ctx context.Context) ([]byte, error)
	Write(ctx context.Context, data []byte) error
	Close() error
}

// Config wires the broker to its device.
type Config struct {
	Store Store
	HID   HID
	// Now is the broker's clock and Synced reports whether it has been set
	// from the network: the broker takes no asks before that.
	Now    func() time.Time
	Synced func() bool
	// Logf takes the broker's log: every step of a request's life as one
	// line ("approvals: req <id> <step> ..."), and what it drops or refuses.
	// No line holds a secret, a key or a key stroke. The device must write
	// these lines where its owner finds them (not below its log level).
	Logf func(format string, args ...any)
	// DialRelay opens the relay's broker WebSocket at url (nil: no relay).
	DialRelay func(ctx context.Context, url string) (Conn, error)
	// Screen takes a JPEG of the target's screen (nil: requests come
	// without one). It may take a few seconds while no session streams.
	Screen func(ctx context.Context) ([]byte, error)
}

const (
	keyFile    = "broker.key"
	rosterFile = "roster.json"

	maxMessage      = 64 << 10
	maxPending      = 8
	asksPerMinute   = 20
	stepWindow      = 60 * time.Second
	pairingLifetime = 5 * time.Minute
	keepDecided     = 2 * time.Minute
	pingEvery       = 15 * time.Second
	idleTimeout     = 45 * time.Second
	authTimeout     = 5 * time.Second
	// A request's timeline has about ten lines: the last twenty or so stay.
	auditSize = 200
	// An approver's app pings its direct socket every 20 s. One that has
	// been silent for longer may be half-open (the Mac asleep or on another
	// network), which the broker only learns at idleTimeout: until then its
	// boxes go through the relay as well.
	directFresh = 25 * time.Second
	// The target's clock is known to about a second (from its ask).
	skewSlack = 2 * time.Second
	noteSize  = 200 // of a note in the log and the recent events
	// What one approver id (or the relay on its behalf) may send: each box
	// costs an HPKE open on the JetKVM's single core.
	boxesPerWindow = 40
	boxWindow      = 10 * time.Second
	syncEvery      = 5 * time.Second
	unlockEvery    = 30 * time.Second
	// What peers who haven't authenticated can make the broker log: one line
	// per reason in this window (the log is on the device's flash).
	quietWindow = 10 * time.Second

	// An open request is pushed to iPhones again until it's answered: a
	// 1Password prompt closes after about a minute, so every 10 s, other
	// requests every 20 s; none in a request's last seconds.
	repeatOnePassword = 10 * time.Second
	repeatOther       = 20 * time.Second
	repeatMinLeft     = 5 * time.Second

	// A request's screen: one grab at a time, given this long.
	screenTimeout = 6 * time.Second
)

// Broker is one JetKVM's approval broker.
type Broker struct {
	cfg  Config
	key  *wire.SigningKey
	seal *wire.SealKey

	// rosterMu serializes roster changes: check, save and swap as one.
	rosterMu  sync.Mutex
	mu        sync.Mutex
	roster    *wire.Roster
	rosterEnv *wire.Envelope
	rosterCh  chan struct{} // closed and replaced when the roster changes
	link      *linkConn
	direct    map[string]map[*approverConn]bool
	relay     *relayConn
	pending   map[string]*pending
	asks      []time.Time          // recent asks, for the rate limit
	pairings  map[string]time.Time // pairing hash -> until
	used      map[string]time.Time // spent pairing hashes, until they'd have expired
	// audit is the recent timeline, a ring of at most auditSize events whose
	// oldest is at auditNext once it is full. auditMu also keeps its log
	// lines in order. It is held while the device's log writes, which may be
	// slow, so it is never taken with b.mu held (nor b.mu with it).
	auditMu   sync.Mutex
	audit     []Event
	auditNext int
	// quiet limits the log lines that peers who haven't authenticated can
	// cause: one per reason per quietWindow (logQuiet).
	quietMu sync.Mutex
	quiet   map[string]*quietLine
	// typing is one step at a time; a step waits its turn with its context,
	// so an abort reaches it while it waits too.
	typing chan struct{}
	// holding counts approved screen requests that haven't ended; holdMu
	// orders the HID.Hold calls that follow it.
	holding int
	holdMu  sync.Mutex
	held    bool
	// Rate limits on what approvers (or the relay, on their behalf) send.
	boxes      map[string]*window
	unlocks    map[string]time.Time // nonce -> until
	lastUnlock map[string]time.Time
	lastSync   map[string]time.Time
	// screening is held while a screen is taken (the device's one core).
	screening chan struct{}
}

// window counts events in a fixed window.
type window struct {
	start   time.Time
	n       int
	dropped bool // logged once per window
}

type pending struct {
	link     *linkConn // the daemon connection that asked
	verified *wire.Verified
	env      *wire.Envelope
	sealKey  *wire.SealKey
	state    string // pending, approved, denied, done, failed, expired, cancelled
	by       string
	asked    time.Time
	// skew is the target's clock minus the broker's, in seconds, as the
	// ask's issued time showed it: the target checks decisions by its own.
	skew      int64
	decided   time.Time
	secret    []byte
	secretSet bool
	ended     time.Time
	// selfDone: the broker called an approved ask done once the target had
	// the decision (nothing to press). The target may still say it refused
	// the decision, which corrects that.
	selfDone bool
	// notify orders the statuses the approvers get: the decision's goes out
	// after the target was told, and the target may end the request before
	// every approver has it. Taken under b.mu only by decide, while the
	// request is pending (nobody else holds it then); else after b.mu.
	notify sync.Mutex
	// stepCancel stops the step running for this request (abort).
	stepCancel context.CancelFunc
	// pushed is when iPhones last got it, repeats how often again.
	pushed  time.Time
	repeats int
	// holds: an approved screen request keeps the session's input blocked.
	holds bool
	// screen is the "screen" message once taken: a sync sends it again.
	screen map[string]any
}

// Event is one line of a request's timeline in the broker's recent history:
// what happened to it (Step, Detail) and the state it was in then. No
// secrets, keys or key strokes; the title only on the "ask" line.
type Event struct {
	At    int64  `json:"at"`
	ID    string `json:"id"`
	Kind  string `json:"kind"`
	Title string `json:"title,omitempty"`
	State string `json:"state"`
	By    string `json:"by,omitempty"`
	Note  string `json:"note,omitempty"`
	// Step: ask, rejected, offered, repeat, screen, no-screen, decided,
	// decision-refused, decision-ignored, step, abort, confirmed, ignored,
	// finished (PROTOCOL.md has each one's detail).
	Step   string `json:"step,omitempty"`
	Detail string `json:"detail,omitempty"`
	Ms     int64  `json:"ms,omitempty"` // how long the step took
}

// event starts a line of p's timeline (b.mu held).
func (p *pending) event(step, format string, args ...any) Event {
	return Event{ID: p.verified.Ask.ID, Kind: p.verified.Ask.Kind, State: p.state, By: p.by, Step: step,
		Detail: fmt.Sprintf(format, args...)}
}

// endEvent is the line that ends p's timeline: how it ended, and how long
// it took from the ask and from the decision (b.mu held).
func (p *pending) endEvent(note string) Event {
	note = clip(note, noteSize)
	e := p.event("finished", "state=%s", p.state)
	if note != "" {
		e.Detail += fmt.Sprintf(" note=%q", note)
	}
	e.Note, e.Ms = note, p.ended.Sub(p.asked).Milliseconds()
	e.Detail += fmt.Sprintf(" total=%dms", e.Ms)
	if !p.decided.IsZero() {
		e.Detail += fmt.Sprintf(" after-decision=%dms", p.ended.Sub(p.decided).Milliseconds())
	}
	return e
}

// trace adds lines to the timeline: the recent events and the log, in the
// same order. Never under b.mu: the device's log may be slow.
func (b *Broker) trace(events ...Event) {
	b.auditMu.Lock()
	defer b.auditMu.Unlock()
	b.traceLocked(events...)
}

// traceLocked is trace with auditMu held.
func (b *Broker) traceLocked(events ...Event) {
	for _, e := range events {
		e.At = b.cfg.Now().Unix()
		// A ring: once full, the newest replaces the oldest in place (a
		// copy of the whole timeline per line cost the device 33 KB).
		if len(b.audit) < auditSize {
			b.audit = append(b.audit, e)
		} else {
			b.audit[b.auditNext] = e
			b.auditNext = (b.auditNext + 1) % auditSize
		}
		id := e.ID
		if id == "" {
			id = "-"
		}
		b.cfg.Logf("approvals: req %s %s %s", id, e.Step, e.Detail)
	}
}

// recent copies the timeline, oldest first.
func (b *Broker) recent() []Event {
	b.auditMu.Lock()
	defer b.auditMu.Unlock()
	if len(b.audit) == 0 {
		return nil
	}
	out := make([]Event, 0, len(b.audit))
	out = append(out, b.audit[b.auditNext:]...)
	return append(out, b.audit[:b.auditNext]...)
}

// quietLine is one reason's window in logQuiet.
type quietLine struct {
	start   time.Time
	dropped int
}

// logQuiet logs a line that peers who haven't authenticated can cause (a
// refused auth, a box that doesn't open): the first of each reason per
// quietWindow, and when that window has passed, how many it left out. Each
// line goes to the device's flash, so a flood mustn't write one per try.
func (b *Broker) logQuiet(reason, format string, args ...any) {
	now := b.cfg.Now()
	b.quietMu.Lock()
	q := b.quiet[reason]
	if q != nil && now.Sub(q.start) < quietWindow {
		q.dropped++
		b.quietMu.Unlock()
		return
	}
	dropped := 0
	if q != nil {
		dropped = q.dropped
	}
	b.quiet[reason] = &quietLine{start: now}
	b.quietMu.Unlock()
	b.logLeftOut(reason, dropped)
	b.cfg.Logf(format, args...)
}

// logLeftOut says how many lines of a reason logQuiet left out in a window.
func (b *Broker) logLeftOut(reason string, n int) {
	if n > 0 {
		b.cfg.Logf("approvals: not logged: %d more of %q within %v", n, reason, quietWindow)
	}
}

// flushQuiet logs how many lines each passed window of logQuiet left out.
func (b *Broker) flushQuiet() {
	now := b.cfg.Now()
	var counts map[string]int // every second: none made while nothing passed
	b.quietMu.Lock()
	for reason, q := range b.quiet {
		if now.Sub(q.start) >= quietWindow {
			if counts == nil {
				counts = map[string]int{}
			}
			counts[reason] = q.dropped
			delete(b.quiet, reason)
		}
	}
	b.quietMu.Unlock()
	for reason, n := range counts {
		b.logLeftOut(reason, n)
	}
}

// clip shortens text from the target or an approver for the log, at a
// character boundary.
func clip(s string, max int) string {
	if len(s) <= max {
		return s
	}
	for max > 0 && !utf8.RuneStart(s[max]) {
		max--
	}
	return s[:max] + "…"
}

// logID is an id from a peer as the log may show it: an ask's id is 32 hex
// characters, an approver's or a target's 24; anything else isn't printed.
func logID(id string) string {
	if len(id) != 32 && len(id) != 24 {
		return "?"
	}
	for _, c := range id {
		if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
			return "?"
		}
	}
	return id
}

func since(start time.Time) int64 { return time.Since(start).Milliseconds() }

type storedKeys struct {
	Sign wire.Bytes `json:"sign"`
	Seal wire.Bytes `json:"seal"`
}

// New loads the broker's keys and roster from the store, making keys the
// first time.
func New(cfg Config) (*Broker, error) {
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	if cfg.Synced == nil {
		cfg.Synced = func() bool { return true }
	}
	if cfg.Logf == nil {
		cfg.Logf = func(string, ...any) {}
	}
	b := &Broker{cfg: cfg, rosterCh: make(chan struct{}), direct: map[string]map[*approverConn]bool{},
		pending: map[string]*pending{}, pairings: map[string]time.Time{}, used: map[string]time.Time{},
		typing: make(chan struct{}, 1), boxes: map[string]*window{}, unlocks: map[string]time.Time{},
		lastUnlock: map[string]time.Time{}, lastSync: map[string]time.Time{}, screening: make(chan struct{}, 1),
		quiet: map[string]*quietLine{}}
	if err := b.loadKeys(); err != nil {
		return nil, err
	}
	data, err := cfg.Store.Load(rosterFile)
	switch {
	case errors.Is(err, os.ErrNotExist):
	case err != nil:
		return nil, err
	default:
		var env wire.Envelope
		if err := json.Unmarshal(data, &env); err != nil {
			return nil, fmt.Errorf("stored roster: %w", err)
		}
		roster, err := wire.AcceptRoster(nil, &env)
		if err != nil {
			return nil, fmt.Errorf("stored roster: %w", err)
		}
		if b.ownRoster(roster) != nil {
			// Keys made anew (lost or reset) next to an old roster: the
			// broker isn't the one that roster names, so it starts off.
			cfg.Logf("approvals: the stored roster names another broker; approvals are off")
			return b, nil
		}
		b.roster, b.rosterEnv = roster, &env
	}
	return b, nil
}

// ownRoster checks that a roster names this broker: its id and both keys.
func (b *Broker) ownRoster(roster *wire.Roster) error {
	if roster.Broker.ID != b.ID() || string(roster.Broker.Key) != string(b.key.Public()) ||
		string(roster.Broker.Seal) != string(b.seal.Public()) {
		return wire.ErrRosterBroker
	}
	return nil
}

func (b *Broker) loadKeys() error {
	data, err := b.cfg.Store.Load(keyFile)
	if errors.Is(err, os.ErrNotExist) {
		if b.key, err = wire.NewSigningKey(); err != nil {
			return err
		}
		if b.seal, err = wire.NewSealKey(); err != nil {
			return err
		}
		data, _ = json.Marshal(storedKeys{Sign: b.key.Scalar(), Seal: b.seal.Scalar()})
		return b.cfg.Store.Save(keyFile, data)
	}
	if err != nil {
		return err
	}
	var k storedKeys
	if err := json.Unmarshal(data, &k); err != nil {
		return fmt.Errorf("stored keys: %w", err)
	}
	if b.key, err = wire.SigningKeyFromScalar(k.Sign); err != nil {
		return err
	}
	b.seal, err = wire.SealKeyFromScalar(k.Seal)
	return err
}

// ID is the broker's kid.
func (b *Broker) ID() string { return b.key.ID() }

// Identity is what a genesis roster must name as its broker.
func (b *Broker) Identity() wire.Broker {
	return wire.Broker{ID: b.key.ID(), Key: b.key.Public(), Seal: b.seal.Public()}
}

// Enable installs a roster through the device's authenticated session: a
// genesis roster when there is none, otherwise an owner-signed update.
func (b *Broker) Enable(env *wire.Envelope) error {
	b.rosterMu.Lock()
	defer b.rosterMu.Unlock()
	b.mu.Lock()
	current := b.roster
	b.mu.Unlock()
	roster, err := wire.AcceptRoster(current, env)
	if err != nil {
		return err
	}
	if err := b.ownRoster(roster); err != nil {
		return err
	}
	return b.setRoster(roster, env)
}

// Disable forgets the roster (the keys stay, so the broker's identity does).
func (b *Broker) Disable() error {
	b.rosterMu.Lock()
	defer b.rosterMu.Unlock()
	b.mu.Lock()
	b.roster, b.rosterEnv = nil, nil
	link := b.link
	var conns []*approverConn
	for _, set := range b.direct {
		for c := range set {
			conns = append(conns, c)
		}
	}
	now := b.cfg.Now()
	var ended []Event
	for _, p := range b.pending {
		b.stopLocked(p)
		if p.state == "pending" || p.state == "approved" {
			p.state, p.ended = "cancelled", now
			wipe(p.secret)
			p.secret = nil
			ended = append(ended, p.endEvent("approvals were turned off"))
		}
	}
	b.signalRoster()
	b.mu.Unlock()
	b.applyHold()
	b.trace(ended...)
	b.cfg.Logf("approvals: off (%d open requests ended)", len(ended))
	// Closing may wait on a peer: never under b.mu.
	for _, c := range conns {
		c.close()
	}
	if link != nil {
		link.close()
	}
	return b.cfg.Store.Remove(rosterFile)
}

// stopLocked ends what an approved screen request still does: its running
// step and its hold on the session's input (b.mu held; applyHold after).
func (b *Broker) stopLocked(p *pending) {
	if p.stepCancel != nil {
		p.stepCancel()
	}
	if p.holds {
		p.holds = false
		b.holding--
	}
}

// applyHold makes the HID's hold follow b.holding.
func (b *Broker) applyHold() {
	b.holdMu.Lock()
	defer b.holdMu.Unlock()
	b.mu.Lock()
	on := b.holding > 0
	b.mu.Unlock()
	if on != b.held {
		b.held = on
		b.cfg.HID.Hold(on)
	}
}

// Enabled reports whether the broker has a roster.
func (b *Broker) Enabled() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.roster != nil
}

// setRoster saves and installs a checked roster (b.rosterMu held).
func (b *Broker) setRoster(roster *wire.Roster, env *wire.Envelope) error {
	data, err := json.Marshal(env)
	if err != nil {
		return err
	}
	if err := b.cfg.Store.Save(rosterFile, data); err != nil {
		return err
	}
	b.mu.Lock()
	b.roster, b.rosterEnv = roster, env
	// Approvers that left lose their connections, a target that left its link.
	var gone []*approverConn
	for id, conns := range b.direct {
		if roster.Approver(id) == nil {
			for c := range conns {
				gone = append(gone, c)
			}
		}
	}
	link := b.link
	var dropLink *linkConn
	if link != nil && roster.Target(link.target) == nil {
		dropLink, link = link, nil
	}
	b.signalRoster()
	// The allow list goes out under the lock, so a relay session starting
	// meanwhile can't send an older one after it.
	if b.relay != nil {
		b.relay.sendAllow(roster)
	}
	b.mu.Unlock()
	for _, c := range gone {
		c.close()
	}
	if dropLink != nil {
		dropLink.close()
	}
	b.cfg.Logf("approvals: roster %d (%d approvers, %d targets)", roster.Seq, len(roster.Approvers), len(roster.Targets))
	if link != nil {
		link.send(map[string]any{"op": "roster", "roster": env})
	}
	for _, a := range roster.Approvers {
		b.deliver(a.ID, map[string]any{"op": "roster", "roster": env}, nil, false)
	}
	return nil
}

// signalRoster wakes whoever waits for a roster change (b.mu held).
func (b *Broker) signalRoster() {
	close(b.rosterCh)
	b.rosterCh = make(chan struct{})
}

// acceptRoster takes a newer roster from the daemon or an approver.
func (b *Broker) acceptRoster(env *wire.Envelope) error {
	b.rosterMu.Lock()
	defer b.rosterMu.Unlock()
	b.mu.Lock()
	current := b.roster
	b.mu.Unlock()
	if current == nil {
		return errors.New("approvals aren't enabled")
	}
	roster, err := wire.AcceptRoster(current, env)
	if err != nil {
		return err
	}
	// An update can't move approvers to another seal key: they would seal
	// to a key this broker doesn't hold.
	if err := b.ownRoster(roster); err != nil {
		return err
	}
	return b.setRoster(roster, env)
}

// State is getApprovalsState's answer.
type State struct {
	Enabled   bool            `json:"enabled"`
	Broker    wire.Broker     `json:"broker"`
	Seq       uint64          `json:"seq,omitempty"`
	Synced    bool            `json:"synced"`
	Relay     string          `json:"relay,omitempty"`
	RelayUp   bool            `json:"relayConnected"`
	Target    string          `json:"target,omitempty"` // the connected daemon's target id
	Approvers []ApproverState `json:"approvers,omitempty"`
	Pending   int             `json:"pending"`
	Recent    []Event         `json:"recent,omitempty"`
}

type ApproverState struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Platform string `json:"platform"`
	Owner    bool   `json:"owner"`
	Direct   bool   `json:"direct"`
}

// State reports the broker for the device's RPC.
func (b *Broker) State() State {
	// The timeline first, alone: its lock waits for the device's log, and
	// b.mu mustn't wait with it.
	s := State{Broker: b.Identity(), Synced: b.cfg.Synced(), Recent: b.recent()}
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.roster == nil {
		return s
	}
	s.Enabled, s.Seq, s.Relay = true, b.roster.Seq, b.roster.Relay
	s.RelayUp = b.relay != nil
	if b.link != nil {
		s.Target = b.link.target
	}
	for _, a := range b.roster.Approvers {
		s.Approvers = append(s.Approvers, ApproverState{ID: a.ID, Name: a.Name, Platform: a.Platform,
			Owner: b.roster.IsOwner(a.ID), Direct: len(b.direct[a.ID]) > 0})
	}
	for _, p := range b.pending {
		if p.state == "pending" {
			s.Pending++
		}
	}
	return s
}

// Run keeps the relay connection up and expires requests until ctx ends.
func (b *Broker) Run(ctx context.Context) {
	if b.cfg.DialRelay != nil {
		go b.runRelay(ctx)
	}
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
			b.expire()
			b.repeat()
			b.flushQuiet()
		}
	}
}

func (b *Broker) expire() {
	now := b.cfg.Now()
	type end struct {
		p               *pending
		id, state, note string
	}
	var expired []end
	var lines []Event
	b.mu.Lock()
	for id, p := range b.pending {
		switch {
		case p.state == "pending" && now.Unix() >= p.verified.Ask.Expires:
			p.state, p.ended = "expired", now
			lines = append(lines, p.endEvent(""))
			expired = append(expired, end{p, id, p.state, ""})
		case p.state == "approved" && wire.Typing(p.verified.Ask.Kind) && now.Sub(p.decided) > stepWindow:
			p.state, p.ended = "failed", now
			wipe(p.secret)
			p.secret = nil
			b.stopLocked(p)
			lines = append(lines, p.endEvent("no steps in time"))
			expired = append(expired, end{p, id, p.state, "no steps in time"})
		case p.state != "pending" && p.state != "approved" && now.Sub(p.ended) > keepDecided &&
			// One the broker called done stays until the target's own
			// timeout has passed: its late "cancel" says it never took the
			// decision (end).
			(!p.selfDone || now.Unix() > p.verified.Ask.Expires+10):
			delete(b.pending, id)
		}
	}
	for hash, until := range b.pairings {
		if now.After(until) {
			delete(b.pairings, hash)
		}
	}
	for hash, until := range b.used {
		if now.After(until) {
			delete(b.used, hash)
		}
	}
	b.mu.Unlock()
	b.applyHold()
	b.trace(lines...)
	for _, e := range expired {
		// Only an expiry leaves pending here; a typing ask that got no
		// steps was approved, and its notification replaced then.
		msg := map[string]any{"op": "status", "id": e.id, "state": e.state}
		if e.note != "" {
			msg["note"] = e.note
		}
		e.p.notify.Lock()
		b.status(e.id, msg, e.state == "expired")
		e.p.notify.Unlock()
	}
}

// repeat pushes open requests to iPhones again until they're answered, each
// time as a notification of its own (its own collapse id: a notification
// replaced under the same id may not alert again); the app takes the copies
// as the request it has, and its extension clears the earlier ones.
func (b *Broker) repeat() {
	now := b.cfg.Now()
	type resend struct {
		id     string
		env    *wire.Envelope
		n      int
		phones []string
		line   Event
	}
	var due []resend
	b.mu.Lock()
	phones := b.phones()
	for _, p := range b.pending {
		if len(phones) == 0 || p.state != "pending" {
			continue
		}
		every := repeatOther
		if p.verified.Ask.Kind == wire.KindOnePassword {
			every = repeatOnePassword
		}
		if now.Sub(p.pushed) < every || time.Unix(p.verified.Ask.Expires, 0).Sub(now) < repeatMinLeft {
			continue
		}
		p.pushed = now
		p.repeats++
		due = append(due, resend{p.verified.Ask.ID, p.env, p.repeats, phones, p.event("repeat", "n=%d", p.repeats)})
	}
	b.mu.Unlock()
	for _, r := range due {
		var sent tally
		for _, id := range r.phones {
			sent.add(b.deliver(id, map[string]any{"op": "request", "request": r.env, "repeat": r.n},
				&push{collapse: fmt.Sprintf("%s.%d", r.id, r.n), repeat: true}, false))
		}
		r.line.Detail += " phones=" + sent.String()
		b.trace(r.line)
	}
}

// phones are the roster's iPhones (b.mu held).
func (b *Broker) phones() []string {
	var ids []string
	if b.roster != nil {
		for _, a := range b.roster.Approvers {
			if a.Platform == "ios" {
				ids = append(ids, a.ID)
			}
		}
	}
	return ids
}

func wipe(b []byte) {
	for i := range b {
		b[i] = 0
	}
}

// push asks the relay to notify the approver's iPhones of a box: one
// notification per collapse id; a quiet one replaces what a request showed
// without a sound.
type push struct {
	collapse string
	quiet    bool
	repeat   bool // the relay may drop repeats first
}

// route is how a box left for an approver.
type route struct{ direct, relay bool }

// tally counts the approvers a message went out to, by route; an approver
// reached both ways counts in both.
type tally struct{ approvers, direct, relay, none int }

func (t *tally) add(r route) {
	t.approvers++
	if r.direct {
		t.direct++
	}
	if r.relay {
		t.relay++
	}
	if !r.direct && !r.relay {
		t.none++
	}
}

func (t tally) String() string {
	return fmt.Sprintf("%d direct=%d relay=%d none=%d", t.approvers, t.direct, t.relay, t.none)
}

// deliver seals msg to one approver, once, and sends the box over its
// direct sockets, and through the relay (pushing when p is set) when no
// direct socket took it or none has shown life lately: a half-open socket
// swallows what it is sent. With both, it always goes through the relay as
// well (a request must not be lost). An approver that gets a box twice
// takes the second for what it has: requests, screens and statuses carry
// their request's id, rosters their seq.
func (b *Broker) deliver(approverID string, msg any, p *push, both bool) route {
	b.mu.Lock()
	var seal []byte
	if b.roster != nil {
		if a := b.roster.Approver(approverID); a != nil {
			seal = a.Seal
		}
	}
	var direct []*approverConn
	for c := range b.direct[approverID] {
		direct = append(direct, c)
	}
	relay := b.relay
	b.mu.Unlock()
	var via route
	if seal == nil {
		b.cfg.Logf("approvals: nothing sent to %s: not an approver (any more)", logID(approverID))
		return via
	}
	if len(direct) == 0 && relay == nil {
		return via // no way to it now: not worth a seal (it syncs when it connects)
	}
	data, err := json.Marshal(msg)
	if err != nil {
		b.cfg.Logf("approvals: nothing sent to %s: %v", approverID, err)
		return via
	}
	box, err := wire.SealBox(seal, data)
	if err != nil {
		b.cfg.Logf("approvals: seal for %s: %v", approverID, err)
		return via
	}
	live := false
	if len(direct) > 0 {
		frame, _ := json.Marshal(map[string]any{"op": "box", "box": wire.Bytes(box)})
		now := b.cfg.Now()
		for _, c := range direct {
			if c.sendRaw(frame) {
				via.direct = true
				live = live || now.Sub(c.lastHeard()) <= directFresh
			}
		}
	}
	if relay != nil && (!live || both) {
		out := map[string]any{"op": "send", "to": approverID, "box": wire.Bytes(box)}
		if p != nil {
			spec := map[string]any{"collapse": p.collapse}
			if p.quiet {
				spec["quiet"] = true
			}
			if p.repeat {
				spec["repeat"] = true
			}
			out["push"] = spec
		}
		via.relay = relay.send(out)
	}
	return via
}

// status tells every approver how request id went. When it just left
// pending, iPhones also get a quiet push that replaces its notification
// (approved elsewhere, denied, expired, withdrawn): nothing keeps asking.
func (b *Broker) status(id string, msg map[string]any, leftPending bool) {
	b.mu.Lock()
	var approvers []wire.Approver
	if b.roster != nil {
		approvers = append(approvers, b.roster.Approvers...)
	}
	b.mu.Unlock()
	for _, a := range approvers {
		var p *push
		if leftPending && a.Platform == "ios" {
			p = &push{collapse: id + ".end", quiet: true}
		}
		b.deliver(a.ID, msg, p, false)
	}
}
