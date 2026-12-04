package broker

// What the broker knows of the target's own checks (S13) and of its unlock
// asks (S18): each test failed before its change.

import (
	"strings"
	"testing"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// daemonGotNothing checks that the broker sent the daemon nothing since.
func daemonGotNothing(t *testing.T, d *daemon, what string) {
	t.Helper()
	d.send(map[string]any{"op": "ping"})
	if m := d.read(); m["op"] != "pong" {
		t.Fatalf("%s: the daemon got %v", what, m)
	}
}

// S13: the target checks a decision's time against its own clock. One it
// would refuse isn't taken: the request stays open for an approver whose
// clock is right, and no approver sees "approved" for it.
func TestDecisionTheTargetWouldRefuseStaysOpen(t *testing.T) {
	h := newHarness(t)
	mac := h.connectApprover(h.mac)
	mac.next("roster")
	phone := h.connectApprover(h.phone)
	phone.next("roster")
	d, _ := h.connectDaemon(h.target)
	// The computer's clock is 50 s behind the JetKVM's.
	id, _ := d.askWith(h.target, h.target.ID(), wire.KindSudo, func(a *wire.Ask) { a.Issued -= 50; a.Expires = a.Issued + 120 })
	reqEnv := envFrom(t, d.read()["request"])
	h.log.wait("req "+id+" ask", "clock=-50s")
	mac.next("request")
	phone.next("request")

	// The Mac's clock is 20 s ahead: fine for the JetKVM, 70 s off for the computer.
	mac.decideWith(reqEnv, func(dec *wire.Decision) { dec.Issued += 20 }, h.mac.presence, "")
	h.log.wait("req "+id+" decision-refused", "from="+h.mac.id, "the target would refuse it", "70 s from the decision's time")
	daemonGotNothing(t, d, "a decision the daemon would refuse")
	h.b.mu.Lock()
	state := h.b.pending[id].state
	h.b.mu.Unlock()
	if state != "pending" {
		t.Fatalf("the request is %s", state)
	}

	// The iPhone's clock is right for both.
	phone.decideWith(reqEnv, func(dec *wire.Decision) { dec.Issued -= 10 }, h.phone.presence, "")
	if m := d.read(); m["op"] != "decision" || m["id"] != id {
		t.Fatalf("daemon got %v", m)
	}
	if st := mac.next("status"); st["state"] != "approved" || st["by"] != h.phone.id {
		t.Fatalf("the first status is %v", st)
	}
}

// S13: the broker calls an approved sudo done once the daemon has the
// decision. A daemon that then still withdraws or fails that request never
// took the decision: the timeline and the approvers learn it.
func TestTargetThatDidNotTakeTheDecisionCorrectsDone(t *testing.T) {
	for name, tc := range map[string]struct {
		say      map[string]any
		wantNote string
	}{
		"cancel":  {map[string]any{"op": "cancel"}, "the target didn't take the decision"},
		"refused": {map[string]any{"op": "done", "ok": false, "note": "decision refused: stale"}, "decision refused: stale"},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			mac := h.connectApprover(h.mac)
			mac.next("roster")
			d, _ := h.connectDaemon(h.target)
			id, _ := d.ask(h.target, wire.KindSudo, wire.SecretNone, false)
			reqEnv := envFrom(t, d.read()["request"])
			mac.next("request")
			mac.decide(reqEnv, wire.Approve, h.mac.presence, "")
			d.read() // decision
			mac.next("status")
			if st := mac.next("status"); st["state"] != "done" {
				t.Fatalf("status %v", st)
			}
			tc.say["id"] = id
			d.send(tc.say)
			st := mac.next("status")
			if st["state"] != "failed" || !strings.Contains(st["note"].(string), tc.wantNote) {
				t.Fatalf("status after the daemon's word: %v", st)
			}
			h.log.wait("req "+id+" finished state=failed", tc.wantNote, "(was done)")
			// Said once: the daemon's next word about it changes nothing.
			d.send(map[string]any{"op": "cancel", "id": id})
			h.log.wait("req "+id+" ignored", "already failed")
		})
	}
}

// A daemon that confirms is in the timeline; a request the daemon itself
// ended isn't corrected by a later word.
func TestTargetsConfirmationAndLateWords(t *testing.T) {
	h := newHarness(t)
	mac := h.connectApprover(h.mac)
	mac.next("roster")
	d, _ := h.connectDaemon(h.target)
	id, _ := d.ask(h.target, wire.KindSudo, wire.SecretNone, false)
	reqEnv := envFrom(t, d.read()["request"])
	mac.next("request")
	mac.decide(reqEnv, wire.Approve, h.mac.presence, "")
	d.read()
	h.log.wait("req " + id + " finished state=done")
	d.send(map[string]any{"op": "done", "id": id, "ok": true})
	h.log.wait("req " + id + " confirmed by the target")

	typed := approveWithSecret(t, h, mac, d, "pw")
	d.send(map[string]any{"op": "done", "id": typed, "ok": true, "note": "typed"})
	h.log.wait("req " + typed + " finished state=done")
	d.send(map[string]any{"op": "cancel", "id": typed})
	h.log.wait("req "+typed+" ignored", "cancelled from the target", "already done")
	if got := h.log.find("req "+typed, "(was done)"); len(got) != 0 {
		t.Fatalf("a request the daemon ended was corrected: %v", got)
	}
}

// S18: the 30 s between an approver's unlock requests count from the unlock
// ask the target raised, not from a request the broker forwarded: one the
// target refused (the screen wasn't locked yet) doesn't block the next.
func TestUnlockCooldownCountsFromTheTargetsAsk(t *testing.T) {
	h := newHarness(t)
	phone := h.connectApprover(h.phone)
	phone.next("roster")
	d, _ := h.connectDaemon(h.target)
	unlock := func() {
		env, _ := wire.Sign(h.phone.transport, "unlock", wire.UnlockRequest{V: 1, Broker: h.b.ID(), Target: h.target.ID(),
			Approver: h.phone.id, Nonce: wire.Nonce(32), Issued: h.now().Unix()})
		phone.sendBox(map[string]any{"op": "unlock", "unlock": env})
	}
	// The target refuses the first (it raises no ask); the second, a moment
	// later, must reach it too.
	for i := 1; i <= 2; i++ {
		unlock()
		if m := d.read(); m["op"] != "unlock" {
			t.Fatalf("unlock request %d: the daemon got %v", i, m)
		}
	}
	if got := h.log.find("unlock from " + h.phone.id + " forwarded to target " + h.target.ID()); len(got) != 2 {
		t.Fatalf("forwarded lines: %v", got)
	}
	// Now the target raises the unlock ask for this approver: 30 s start.
	id, _ := d.askWith(h.target, h.target.ID(), wire.KindUnlock, func(a *wire.Ask) { a.Secret, a.RequestedBy = wire.SecretMac, h.phone.id })
	if m := d.read(); m["op"] != "request" {
		t.Fatalf("unlock ask: %v", m)
	}
	unlock()
	h.log.wait("unlock from "+h.phone.id+" dropped", "the target raised its last one", "one every 30s")
	daemonGotNothing(t, d, "an unlock request within 30 s of the target's unlock ask")
	// The ask ends; 30 s after it was raised the next request passes.
	d.send(map[string]any{"op": "cancel", "id": id})
	h.offset.Add(int64(unlockEvery + time.Second))
	unlock()
	if m := d.read(); m["op"] != "unlock" {
		t.Fatalf("unlock request after 30 s: the daemon got %v", m)
	}
}

// A refused unlock request is in the log with its reason.
func TestRefusedUnlockIsLogged(t *testing.T) {
	h := newHarness(t)
	phone := h.connectApprover(h.phone)
	phone.next("roster")
	sign := func(key *wire.SigningKey, issued int64, nonce []byte) *wire.Envelope {
		env, _ := wire.Sign(key, "unlock", wire.UnlockRequest{V: 1, Broker: h.b.ID(), Target: h.target.ID(),
			Approver: h.phone.id, Nonce: nonce, Issued: issued})
		return env
	}
	now := time.Now().Unix()
	// No target is connected.
	phone.sendBox(map[string]any{"op": "unlock", "unlock": sign(h.phone.transport, now, wire.Nonce(32))})
	h.log.wait("unlock from "+h.phone.id+" dropped", "no target is connected")
	d, _ := h.connectDaemon(h.target)
	// Signed with the wrong key, stale, then one request twice.
	phone.sendBox(map[string]any{"op": "unlock", "unlock": sign(h.phone.presence, now, wire.Nonce(32))})
	h.log.wait("unlock from "+h.phone.id+" refused", "signed by an unexpected key")
	phone.sendBox(map[string]any{"op": "unlock", "unlock": sign(h.phone.transport, now-120, wire.Nonce(32))})
	h.log.wait("unlock from "+h.phone.id+" refused", "outside the allowed clock skew")
	nonce := wire.Nonce(32)
	for i := 0; i < 2; i++ {
		phone.sendBox(map[string]any{"op": "unlock", "unlock": sign(h.phone.transport, now, nonce)})
	}
	if m := d.read(); m["op"] != "unlock" {
		t.Fatalf("daemon got %v", m)
	}
	h.log.wait("unlock from "+h.phone.id+" dropped", "a replay")
	daemonGotNothing(t, d, "a replayed unlock request")
}
