package rig

import (
	"bytes"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// TestCommandLine drives the built approvals-rig as the owner will: enroll
// with a pairing code, status, run (the real remote daemon in user mode,
// commands through an ssh that runs them on this Mac), leave.
func TestCommandLine(t *testing.T) {
	optIn(t)
	remote := remoteBinary(t)
	tmp := t.TempDir()
	bin := filepath.Join(tmp, "approvals-rig")
	if out, err := exec.Command("go", "build", "-o", bin, "github.com/wottpal/blitzkvm/tools/approvals-rig").CombinedOutput(); err != nil {
		t.Fatalf("go build: %v\n%s", err, out)
	}
	if err := os.WriteFile(filepath.Join(tmp, "ssh"), []byte(fakeSSH), 0o700); err != nil {
		t.Fatal(err)
	}
	state, err := os.MkdirTemp("", "rig")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(state) })
	// blitzkvm-remote as the installed one answers: the user-mode daemon's.
	wrapper := filepath.Join(tmp, "blitzkvm-remote")
	script := "#!/bin/sh\nexec " + shellQuote(remote) + ` "$@" --user-mode --state ` + shellQuote(state) + "\n"
	if err := os.WriteFile(wrapper, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}

	identity, err := exec.Command(remote, "daemon", "--user-mode", "--state", state, "--print-identity").Output()
	if err != nil {
		t.Fatal(err)
	}
	var target struct {
		ID  string     `json:"id"`
		Key wire.Bytes `json:"key"`
	}
	if err := json.Unmarshal(identity, &target); err != nil {
		t.Fatal(err)
	}
	w := newWorld(t, false, wire.Target{ID: target.ID, Name: "This Mac (user mode)", Key: target.Key})
	genesis, _ := json.Marshal(w.owner.genesisEnv)
	if err := os.WriteFile(filepath.Join(state, "genesis.json"), genesis, 0o600); err != nil {
		t.Fatal(err)
	}
	if out, err := exec.Command(remote, "daemon", "--user-mode", "--state", state, "--install-roster", filepath.Join(state, "genesis.json")).CombinedOutput(); err != nil {
		t.Fatalf("install-roster: %v\n%s", err, out)
	}
	daemon := exec.Command(remote, "daemon", "--user-mode", "--state", state, "--link", w.srv.ApprovalsLinkAddr())
	var daemonLog bytes.Buffer
	daemon.Stdout, daemon.Stderr = &daemonLog, &daemonLog
	if err := daemon.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = daemon.Process.Signal(syscall.SIGTERM)
		_ = daemon.Wait()
		if t.Failed() {
			t.Logf("the remote daemon's log:\n%s", daemonLog.String())
		}
	})

	dir := filepath.Join(tmp, "TestRig")
	out := filepath.Join(tmp, "report")
	rig := func(wantExit int, args ...string) string {
		t.Helper()
		cmd := exec.Command(bin, append([]string{"--dir", dir}, args...)...)
		cmd.Env = append(os.Environ(), "PATH="+tmp+":"+os.Getenv("PATH"))
		output, err := cmd.CombinedOutput()
		exit := 0
		if err != nil {
			exit = cmd.ProcessState.ExitCode()
		}
		if exit != wantExit {
			t.Fatalf("approvals-rig %v: exit %d, want %d\n%s", args, exit, wantExit, output)
		}
		t.Logf("$ approvals-rig %s (exit %d)\n%s", strings.Join(args, " "), exit, output)
		return string(output)
	}

	if got := rig(1, "status"); !strings.Contains(got, "Not enrolled") {
		t.Errorf("status before enrolling: %s", got)
	}
	if got := rig(1, "run", "--ssh", "alex@192.168.1.40", "--all"); !strings.Contains(got, "not enrolled") {
		t.Errorf("run before enrolling: %s", got)
	}
	got := rig(0, "enroll", "--pairing", w.owner.invite(w.base, ""), "--timeout", "20s")
	for _, want := range []string{"can approve sudo", "approvals-rig leave", "untick \"Also an owner\"", "It is not an owner", "This Mac (user mode)"} {
		if !strings.Contains(got, want) {
			t.Errorf("enroll doesn't say %q:\n%s", want, got)
		}
	}
	if info, err := os.Stat(IdentityPath(dir)); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("the keys' file: %v %v", info, err)
	}
	if got := rig(1, "enroll", "--pairing", w.owner.invite(w.base, ""), "--timeout", "2s"); !strings.Contains(got, "already enrolled") {
		t.Errorf("a second enroll: %s", got)
	}
	got = rig(0, "status")
	for _, want := range []string{"an approver (not an owner)", "Channel direct: up", "This Mac (user mode)", "can approve sudo"} {
		if !strings.Contains(got, want) {
			t.Errorf("status doesn't say %q:\n%s", want, got)
		}
	}

	for deadline := time.Now().Add(10 * time.Second); w.srv.Approvals().State().Target == ""; time.Sleep(50 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("the daemon didn't connect\n%s", daemonLog.String())
		}
	}
	if got := rig(1, "run", "--ssh", "alex@192.168.1.40", "--scenarios", "confirm-approve", "--out", filepath.Join(filepath.Dir(remote), "report")); !strings.Contains(got, "inside a git repository") {
		t.Errorf("a report inside the repository: %s", got)
	}
	if got := rig(1, "run", "--ssh", "alex@192.168.1.40", "--scenarios", "op-unlocked", "--op-subcommand", "item get x"); !strings.Contains(got, "reads no item") {
		t.Errorf("another op subcommand: %s", got)
	}
	got = rig(0, "run", "--ssh", "alex@192.168.1.40", "--scenarios", "confirm-approve,confirm-deny,sudo-approve", "--remote-bin", wrapper, "--out", out)
	for _, want := range []string{"2 passed, 0 failed, 1 skipped", "Report: " + filepath.Join(out, "index.html"), "can approve sudo",
		"sudo approvals aren't installed"} {
		if !strings.Contains(got, want) {
			t.Errorf("run doesn't say %q:\n%s", want, got)
		}
	}
	id, err := LoadIdentity(dir)
	if err != nil {
		t.Fatal(err)
	}
	parsed := checkReport(t, out, id)
	if parsed.Remote != "ssh alex@192.168.1.40" || len(parsed.Results) != 3 || parsed.Results[0].Requests[0].Requester == nil {
		t.Errorf("report: remote %q, %d results", parsed.Remote, len(parsed.Results))
	}
	// A failing scenario makes run exit 1 (the report is still written).
	if got := rig(1, "run", "--ssh", "alex@192.168.1.40", "--scenarios", "confirm-approve", "--remote-bin", "/usr/bin/false", "--out", out+"2"); !strings.Contains(got, "0 passed, 1 failed") {
		t.Errorf("a failing run: %s", got)
	}

	got = rig(0, "leave")
	if !strings.Contains(got, "Deleted the test rig's keys") || !strings.Contains(got, "Revoke it now") || !strings.Contains(got, Grouped(id.ID())) {
		t.Errorf("leave: %s", got)
	}
	if _, err := os.Stat(IdentityPath(dir)); !os.IsNotExist(err) {
		t.Error("leave left the keys")
	}
	rig(1, "status")
	if got := rig(0, "leave"); !strings.Contains(got, "no keys") {
		t.Errorf("leave twice: %s", got)
	}
}
