package rig

import (
	"context"
	"errors"
	"strings"
	"testing"
)

// refusingRunner fails every command, as ssh does when its login is refused.
type refusingRunner struct{ started int }

func (r *refusingRunner) Start(context.Context, Cmd) (*Proc, error) {
	r.started++
	return nil, errors.New("Permission denied (publickey)")
}
func (r *refusingRunner) Describe() string { return "ssh alex@192.168.1.40" }
func (r *refusingRunner) Close() error     { return nil }

// A remote Mac the rig can't reach stops the run with why: before, every
// scenario was skipped as "the SSH user () isn't logged in at the screen".
func TestRunStopsWhenThePreflightFails(t *testing.T) {
	optIn(t)
	s := newScripted(t)
	runner := &refusingRunner{}
	_, err := Run(s.ctx, s.config("confirm-approve", "op-unlocked"), s.rig, runner)
	if err == nil || !strings.Contains(err.Error(), "can't run commands on the remote Mac") ||
		!strings.Contains(err.Error(), "Permission denied") {
		t.Fatalf("err = %v, want the preflight's failure", err)
	}
	if runner.started != 1 {
		t.Fatalf("%d commands started, want only the preflight", runner.started)
	}
}
