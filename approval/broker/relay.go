package broker

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"sync"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// relayConn is the broker's WebSocket to the relay.
type relayConn struct {
	c    Conn
	out  chan []byte
	done chan struct{}
	once sync.Once
	logf func(format string, args ...any)
}

// send queues one message for the relay; false when the connection is gone
// or doesn't take it.
func (r *relayConn) send(msg any) bool {
	data, err := json.Marshal(msg)
	if err != nil {
		return false
	}
	select {
	case r.out <- data:
		return true
	case <-r.done:
		return false
	default:
		r.logf("approvals: relay: its connection didn't take %d messages; closed", cap(r.out))
		go r.close() // closing may wait on the relay
		return false
	}
}

// announce tells the relay about a pairing, by its hash.
func (r *relayConn) announce(hash []byte, until time.Time) {
	r.send(map[string]any{"op": "pairing", "hash": wire.Bytes(hash), "expires": until.Unix()})
}

func (r *relayConn) close() {
	r.once.Do(func() {
		close(r.done)
		_ = r.c.Close()
	})
}

type allowed struct {
	ID        string     `json:"id"`
	Transport wire.Bytes `json:"transport"`
	Platform  string     `json:"platform"`
}

func (r *relayConn) sendAllow(roster *wire.Roster) {
	list := make([]allowed, 0, len(roster.Approvers))
	for _, a := range roster.Approvers {
		list = append(list, allowed{ID: a.ID, Transport: a.Transport, Platform: a.Platform})
	}
	r.send(map[string]any{"op": "allow", "approvers": list})
}

// runRelay keeps a connection to the roster's relay, reconnecting with
// backoff, and follows roster changes.
func (b *Broker) runRelay(ctx context.Context) {
	backoff := time.Second
	for ctx.Err() == nil {
		b.mu.Lock()
		url := ""
		if b.roster != nil {
			url = strings.TrimRight(b.roster.Relay, "/")
		}
		changed := b.rosterCh
		b.mu.Unlock()
		if url == "" {
			select {
			case <-ctx.Done():
			case <-changed:
			}
			continue
		}
		started := time.Now()
		err := b.relaySession(ctx, url, changed)
		if ctx.Err() != nil {
			return
		}
		if err != nil {
			b.cfg.Logf("approvals: relay: %v", err)
		}
		if time.Since(started) > time.Minute {
			backoff = time.Second
		}
		select {
		case <-ctx.Done():
		case <-changed:
			backoff = time.Second
		case <-time.After(backoff):
			backoff = min(backoff*2, time.Minute)
		}
	}
}

type relayMsg struct {
	Op    string     `json:"op"`
	Nonce wire.Bytes `json:"nonce"`
	From  *string    `json:"from"`
	Box   wire.Bytes `json:"box"`
}

func (b *Broker) relaySession(ctx context.Context, base string, changed <-chan struct{}) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	c, err := b.cfg.DialRelay(ctx, base+"/v1/b/"+b.ID()+"/ws")
	if err != nil {
		return err
	}
	r := &relayConn{c: c, out: make(chan []byte, 1024), done: make(chan struct{}), logf: b.cfg.Logf}
	defer r.close()
	// Only another relay (or none) ends the session: a roster that keeps
	// the relay is sent through it, to the approvers it just admitted too.
	go func() {
		for {
			select {
			case <-ctx.Done():
			case <-r.done:
			case <-changed:
				b.mu.Lock()
				same := b.roster != nil && strings.TrimRight(b.roster.Relay, "/") == base
				changed = b.rosterCh
				b.mu.Unlock()
				if same {
					continue
				}
			}
			r.close()
			return
		}
	}()
	read := func() (*relayMsg, error) {
		readCtx, done := context.WithTimeout(ctx, 2*idleTimeout)
		defer done()
		data, err := c.Read(readCtx)
		if err != nil {
			return nil, err
		}
		var m relayMsg
		if err := json.Unmarshal(data, &m); err != nil {
			return nil, err
		}
		return &m, nil
	}
	hello, err := read()
	if err != nil {
		return err
	}
	if hello.Op != "hello" || len(hello.Nonce) != 32 {
		return errors.New("unexpected relay hello")
	}
	auth, err := wire.Sign(b.key, "relay", wire.RelayAuth{V: 1, Role: "broker", Broker: b.ID(), Key: b.key.Public(),
		Endpoint: "socket", Nonce: hello.Nonce, Issued: b.cfg.Now().Unix()})
	if err != nil {
		return err
	}
	data, _ := json.Marshal(map[string]any{"op": "auth", "auth": auth})
	if err := c.Write(ctx, data); err != nil {
		return err
	}
	go func() {
		for {
			select {
			case data := <-r.out:
				if err := c.Write(ctx, data); err != nil {
					select {
					case <-r.done: // closed on purpose
					default:
						b.cfg.Logf("approvals: relay: write failed: %v", err)
					}
					r.close()
					return
				}
			case <-r.done:
				return
			}
		}
	}()
	// The allow list and live pairings go out as the session is installed,
	// under the lock, so setRoster's next list can only follow them.
	b.mu.Lock()
	b.relay = r
	if b.roster != nil {
		r.sendAllow(b.roster)
	}
	now := b.cfg.Now()
	for hash, until := range b.pairings {
		if until.After(now) {
			r.announce([]byte(hash), until)
		}
	}
	b.mu.Unlock()
	defer func() {
		b.mu.Lock()
		if b.relay == r {
			b.relay = nil
		}
		b.mu.Unlock()
	}()
	b.cfg.Logf("approvals: relay connected")
	ping := time.NewTicker(30 * time.Second)
	defer ping.Stop()
	go func() {
		for {
			select {
			case <-ping.C:
				r.send(map[string]string{"op": "ping"})
			case <-r.done:
				return
			}
		}
	}()
	for {
		m, err := read()
		if err != nil {
			return err
		}
		if m.Op == "from" && m.From != nil {
			b.fromApprover(*m.From, m.Box)
		}
	}
}
