package rig

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// EnrollOptions is one enrollment.
type EnrollOptions struct {
	Dir  string
	Name string
	// Pairing is the owner's pairing code (blitzkvm-pair:…).
	Pairing string
	// Device and Relay replace what the code says about where the JetKVM
	// and the relay are.
	Device, Relay string
	// Timeout is how long the owner has to add the rig (a pairing code
	// lives 5 minutes).
	Timeout time.Duration
	Logf    func(format string, args ...any)
}

// ErrOwner means the owner added the rig as an owner, which it must
// never be: an owner's key adds and removes approvers.
var ErrOwner = errors.New("the test rig was added as an owner: Revoke it in BlitzKVM › Settings › Approvals and add it again with \"Also an owner\" unticked")

// Enroll makes the rig's keys, asks the broker to join with the owner's
// pairing code and waits until an owner has added it.
func Enroll(ctx context.Context, o EnrollOptions) (*Identity, error) {
	logf := o.Logf
	if logf == nil {
		logf = func(string, ...any) {}
	}
	inv, err := ParseInvite(o.Pairing)
	if err != nil {
		return nil, err
	}
	switch existing, err := LoadIdentity(o.Dir); {
	case err == nil && existing.Broker.ID != inv.Broker.ID:
		return nil, fmt.Errorf("already enrolled with another JetKVM (%s): run `approvals-rig leave` first", existing.Broker.ID)
	case err == nil && existing.DecodedRoster() != nil:
		return nil, fmt.Errorf("already enrolled with this JetKVM as %q (ID %s): see `approvals-rig status`", existing.Name, Grouped(existing.ID()))
	case err != nil && !errors.Is(err, ErrNotEnrolled):
		return nil, err
	}
	if o.Name == "" {
		o.Name = DefaultName
	}
	if o.Timeout <= 0 {
		o.Timeout = 5 * time.Minute
	}
	id, err := NewIdentity(o.Name, inv)
	if err != nil {
		return nil, err
	}
	if o.Device != "" {
		id.Direct = o.Device
	}
	if o.Relay != "" {
		id.Relay = o.Relay
	}
	if !strings.Contains(id.Direct, "://") && id.Direct != "" {
		id.Direct = "http://" + id.Direct
	}
	if err := id.Save(o.Dir); err != nil {
		return nil, err
	}
	logf("New approver keys are in %s (mode 0600).", IdentityPath(o.Dir))
	logf("%s", KeyWarning)
	via, err := sendEnrollment(ctx, id, inv)
	if err != nil {
		return nil, fmt.Errorf("%w (the keys stay in %s: `approvals-rig leave` deletes them)", err, IdentityPath(o.Dir))
	}
	logf("")
	logf("Asked %s to join (%s) as:", firstLine(inv.Name, "the JetKVM"), via)
	logf("    %s", id.Name)
	logf("    ID %s", Grouped(id.ID()))
	logf("In BlitzKVM's pairing sheet (Settings › Approvals › Pair iPhone…), under \"Asking to Join\": compare the ID, untick \"Also an owner\", then click Add (Touch ID).")
	logf("Waiting up to %v …", o.Timeout)

	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	a := NewApprover(id, o.Dir)
	if err := a.Start(ctx); err != nil {
		return nil, err
	}
	if !a.WaitAdmitted(ctx, o.Timeout) {
		why := "no owner added the test rig in time"
		if problems := a.Problems(); len(problems) > 0 {
			why += " (" + problems[len(problems)-1] + ")"
		}
		return nil, fmt.Errorf("%s; the keys stay in %s: enroll again with a new code, or `approvals-rig leave`", why, IdentityPath(o.Dir))
	}
	roster, _, owner := a.Roster()
	logf("Added: the test rig is on roster %d.", roster.Seq)
	for _, t := range roster.Targets {
		logf("    remote computer: %s (ID %s)", t.Name, Grouped(t.ID))
	}
	if owner {
		return id, ErrOwner
	}
	return id, nil
}

// StatusInfo is what `status` reports.
type StatusInfo struct {
	Path     string
	Name, ID string
	Created  time.Time
	Broker   wire.Broker
	Direct   string
	Relay    string
	// Admitted: a roster lists the rig. Owner: as an owner (it never should).
	Admitted, Owner bool
	Seq             uint64
	Targets         []wire.Target
	// Routes says "up" for each route tried, or why it is down.
	Routes map[Route]string
}

// CheckStatus tries the identity's channels for up to wait.
func CheckStatus(ctx context.Context, id *Identity, dir string, wait time.Duration) *StatusInfo {
	info := &StatusInfo{Path: IdentityPath(dir), Name: id.Name, ID: id.ID(), Created: time.Unix(id.Created, 0), Broker: id.Broker,
		Direct: id.Direct, Relay: id.Relay, Routes: map[Route]string{}}
	want := 0
	if id.Direct != "" {
		want++
	}
	if id.Relay != "" {
		want++
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	a := NewApprover(id, dir)
	if a.Start(ctx) == nil {
		a.wait(ctx, wait, func() bool { return len(a.conns) == want })
		// A moment for the roster that follows the login.
		a.wait(ctx, time.Second, func() bool { return false })
	}
	up := a.Up()
	for route, known := range map[Route]bool{RouteDirect: id.Direct != "", RouteRelay: id.Relay != ""} {
		switch {
		case !known:
		case up[route]:
			info.Routes[route] = "up"
		default:
			info.Routes[route] = "down: " + firstLine(a.LastError(route), "no answer in time")
		}
	}
	if roster, admitted, owner := a.Roster(); roster != nil {
		info.Admitted, info.Owner, info.Seq, info.Targets = admitted, owner, roster.Seq, roster.Targets
	}
	return info
}
