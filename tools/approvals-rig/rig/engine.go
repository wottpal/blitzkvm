package rig

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// WrongPassword is what the rig lets the JetKVM type where a password is
// asked for. It is no one's password: the request must fail, and how it
// fails shows that the keys reached the right field. Printable ASCII in
// lower case only, so every layout's key map can type it.
const WrongPassword = "approvals-rig-wrong-password"

// Outcomes of a scenario.
const (
	Passed  = "passed"
	Failed  = "failed"
	Skipped = "skipped"
)

// Config is one run.
type Config struct {
	Commands Commands
	// Scenarios to run, in this order (lock-screen always goes last).
	Scenarios []string
	Repeat    int
	// Between runs before each repeat (the owner changes the remote
	// display's resolution meanwhile); nil: no pause.
	Between     func(iteration int)
	CollectLogs bool
	// Target is the target's id, when the roster lists more than one.
	Target string
	// AsksPerMinute paces the rig's own asks below the remote side's limit
	// of 8 a minute per user, which other work on that Mac shares.
	AsksPerMinute int
	Timing        Timing
	// Logf takes progress lines.
	Logf func(format string, args ...any)
}

// Timing holds the waits; tests shorten them.
type Timing struct {
	// Detect: from a trigger to its request. Screen prompts take longer
	// (the app has to show them, the agent to see them).
	Detect, ScreenDetect time.Duration
	// Picture: how long a decision waits for the picture of the screen.
	Picture time.Duration
	// Final: from a decision to the final state; Typing for screen
	// requests, whose steps may take the broker's minute.
	Final, Typing time.Duration
	// Exit: from the final state to the trigger command's end.
	Exit time.Duration
	// Prompt: how long 1Password takes to close a prompt nobody answers.
	Prompt time.Duration
	// KeepRunning: how long the agent may take to start 1Password again.
	KeepRunning time.Duration
	// Settle: after 1Password started, before it is asked.
	Settle time.Duration
	// Utility: a command that only reads or sets something.
	Utility time.Duration
	// Gone: how long the screen may take to follow the rig (its dialog to
	// go, the screen to lock).
	Gone time.Duration
	// ConfirmExpiry is the lifetime of the confirm left to expire (the
	// remote side's shortest is 10 s).
	ConfirmExpiry int
}

// DefaultTiming is for the real rig.
func DefaultTiming() Timing {
	return Timing{Detect: 15 * time.Second, ScreenDetect: 30 * time.Second, Picture: 8 * time.Second,
		Final: 15 * time.Second, Typing: 80 * time.Second, Exit: 15 * time.Second, Prompt: 90 * time.Second,
		KeepRunning: 50 * time.Second, Settle: 4 * time.Second, Utility: 30 * time.Second, Gone: 10 * time.Second, ConfirmExpiry: 10}
}

// Check is one thing a scenario verified.
type Check struct {
	Name string `json:"name"`
	OK   bool   `json:"ok"`
	Got  string `json:"got,omitempty"`
	Want string `json:"want,omitempty"`
}

// StepNote is one line of what the rig did or saw.
type StepNote struct {
	At   time.Time `json:"at"`
	Text string    `json:"text"`
}

// CommandRecord is one command the rig ran on the remote Mac.
type CommandRecord struct {
	Name        string    `json:"name"`
	Script      string    `json:"script"`
	Trigger     bool      `json:"trigger,omitempty"`
	Started     time.Time `json:"started"`
	Ended       time.Time `json:"ended,omitempty"`
	DurationMs  int64     `json:"durationMs"`
	Exit        int       `json:"exit"`
	Error       string    `json:"error,omitempty"`
	Interrupted bool      `json:"interrupted,omitempty"`
	Output      []Line    `json:"output,omitempty"`

	proc *Proc
}

// Timings are a request's derived numbers, in milliseconds; nil where the
// event didn't happen.
type Timings struct {
	// Detect: trigger to request. Picture: trigger to the picture of the
	// screen. Act: decision to final state. Total: trigger to final state.
	Detect  *int64 `json:"detectMs"`
	Picture *int64 `json:"pictureMs"`
	Act     *int64 `json:"actMs"`
	Total   *int64 `json:"totalMs"`
}

// RequestRecord is everything about one request, for the report.
type RequestRecord struct {
	// Role: primary, second, retry or screen-check.
	Role        string              `json:"role"`
	ID          string              `json:"id"`
	Kind        string              `json:"kind"`
	Title       string              `json:"title"`
	Detail      string              `json:"detail,omitempty"`
	Code        string              `json:"code"`
	Secret      string              `json:"secret"`
	Grantable   bool                `json:"grantable,omitempty"`
	RequestedBy string              `json:"requestedBy,omitempty"`
	Requester   *wire.Requester     `json:"requester,omitempty"`
	Evidence    *wire.Evidence      `json:"evidence,omitempty"`
	Issued      int64               `json:"issued"`
	Expires     int64               `json:"expires"`
	TriggerAt   time.Time           `json:"triggerAt"`
	Received    map[Route]time.Time `json:"received"`
	Picture     *PictureRecord      `json:"picture,omitempty"`
	Decision    *Sent               `json:"decision,omitempty"`
	Statuses    []Status            `json:"statuses"`
	Final       *Status             `json:"final,omitempty"`
	Timings     Timings             `json:"timings"`

	req *Request
}

// Result is one scenario's run.
type Result struct {
	Scenario  string           `json:"scenario"`
	Title     string           `json:"title"`
	About     string           `json:"about"`
	Iteration int              `json:"iteration"`
	Outcome   string           `json:"outcome"`
	Note      string           `json:"note,omitempty"`
	Started   time.Time        `json:"started"`
	Ended     time.Time        `json:"ended"`
	Checks    []Check          `json:"checks,omitempty"`
	Steps     []StepNote       `json:"steps,omitempty"`
	Commands  []*CommandRecord `json:"commands,omitempty"`
	Requests  []*RequestRecord `json:"requests,omitempty"`
	// Display is the remote main display in points, where a request's
	// evidence told it: runs at different sizes are compared by it.
	Display *wire.Size `json:"display,omitempty"`
	// RemoteLog holds the remote daemon's lines from this scenario's time
	// (with --collect-logs).
	RemoteLog []string `json:"remoteLog,omitempty"`

	skip string
}

func (r *Result) check(name string, ok bool, got, want string) bool {
	r.Checks = append(r.Checks, Check{Name: name, OK: ok, Got: got, Want: want})
	return ok
}

func (r *Result) fail(format string, args ...any) {
	r.Checks = append(r.Checks, Check{Name: fmt.Sprintf(format, args...), OK: false})
}

// primary is the scenario's main request.
func (r *Result) primary() *RequestRecord {
	for _, q := range r.Requests {
		if q.Role == "primary" {
			return q
		}
	}
	return nil
}

// Scenario is one test: what must hold before it, what it triggers and
// answers, and what it expects.
type Scenario struct {
	ID    string
	Title string
	About string
	// Screen: it shows something on the remote Mac's screen.
	Screen bool
	// Pre are checked in turn; the first that doesn't hold skips the
	// scenario with its reason.
	Pre []Precondition
	// Simple scenarios are data; the others have their own Run.
	Simple *Simple
	Run    func(e *Env, r *Result)
}

// Precondition holds or says why not.
type Precondition func(e *Env, r *Result) (reason string)

// Simple is a scenario of one trigger, one request and one answer.
type Simple struct {
	// Kind of the request the trigger must raise.
	Kind string
	// Trigger builds the command; marker names this run's request.
	Trigger func(e *Env, marker string) Cmd
	// Title is the request's title for the marker (the request is the
	// rig's own only with it).
	Title func(marker string) string
	// Answer: "approve", "deny" or "" (left to expire).
	Answer string
	// WantState and WantNote: the final state and a part of its note.
	WantState, WantNote string
	// WantExit: the trigger's exit status; -1: any but 0.
	WantExit int
	// Interrupt the trigger once the request ended (a denied sudo then
	// asks for the password).
	Interrupt bool
}

// Env is a run in progress.
type Env struct {
	ctx      context.Context
	cfg      Config
	cmd      Commands
	approver *Approver
	runner   Runner
	nonce    string
	seq      int
	pre      map[string]string // the preflight's answers
	asks     []time.Time
	// wrongUsed: kinds the wrong password was used for (once per run each:
	// a second wrong password may lock an account out).
	wrongUsed map[string]bool
	workDir   string
	files     []string
	// What the run changed and puts back at its end.
	keepOriginal   string
	onePassAtStart string
	report         *Report
}

func (e *Env) logf(format string, args ...any) {
	if e.cfg.Logf != nil {
		e.cfg.Logf(format, args...)
	}
}

// note adds a line to the scenario's record.
func (e *Env) note(r *Result, format string, args ...any) {
	text := fmt.Sprintf(format, args...)
	r.Steps = append(r.Steps, StepNote{At: time.Now(), Text: text})
	e.logf("    %s", text)
}

// marker names one request of this run: no one else's has it.
func (e *Env) marker(what string) string {
	e.seq++
	return fmt.Sprintf("approvals-rig-%s-%s-%d", e.nonce, what, e.seq)
}

// pace waits until n more asks stay within the rig's asks a minute.
func (e *Env) pace(n int) {
	limit := e.cfg.AsksPerMinute
	if limit <= 0 {
		return
	}
	for e.ctx.Err() == nil {
		now := time.Now()
		recent := e.asks[:0]
		for _, at := range e.asks {
			if now.Sub(at) < 61*time.Second {
				recent = append(recent, at)
			}
		}
		e.asks = recent
		if len(e.asks)+n <= limit || len(e.asks) == 0 {
			break
		}
		wait := 61*time.Second - now.Sub(e.asks[0])
		e.logf("    waiting %v: the rig asks at most %d times a minute", wait.Round(time.Second), limit)
		select {
		case <-time.After(wait):
		case <-e.ctx.Done():
		}
	}
	for range n {
		e.asks = append(e.asks, time.Now())
	}
}

// start runs a command and records it.
func (e *Env) start(r *Result, c Cmd, trigger bool) *CommandRecord {
	rec := &CommandRecord{Name: c.Name, Script: c.Script, Trigger: trigger, Started: time.Now(), Exit: -1}
	r.Commands = append(r.Commands, rec)
	p, err := e.runner.Start(e.ctx, c)
	if err != nil {
		rec.Error = err.Error()
		rec.Ended = time.Now()
		return rec
	}
	rec.proc = p
	return rec
}

// settle fills a command's record once it ended (or was given up).
func (rec *CommandRecord) settle() {
	p := rec.proc
	if p == nil {
		return
	}
	rec.Started = p.Started()
	lines := p.Lines()
	if len(lines) > 40 {
		lines = lines[len(lines)-40:]
	}
	rec.Output = lines
	if p.Running() {
		rec.Error = "still running"
		return
	}
	exit, err := p.Exit()
	rec.Exit, rec.Ended = exit, p.Ended()
	rec.DurationMs = rec.Ended.Sub(rec.Started).Milliseconds()
	if err != nil {
		rec.Error = err.Error()
	}
}

// trigger starts a command that raises a request.
func (e *Env) trigger(r *Result, c Cmd) *CommandRecord {
	e.pace(1)
	rec := e.start(r, c, true)
	if rec.proc != nil {
		// Times count from when the script started over there, not from
		// when ssh did here.
		rec.proc.WaitStarted(e.ctx, 15*time.Second)
	}
	return rec
}

// util runs a short command to its end.
func (e *Env) util(r *Result, c Cmd) (out string, ok bool) {
	rec := e.start(r, c, false)
	if rec.proc == nil {
		return "", false
	}
	if !rec.proc.Wait(e.ctx, e.cfg.Timing.Utility) {
		rec.proc.Kill()
		rec.proc.Wait(context.Background(), 3*time.Second)
	}
	rec.settle()
	return strings.TrimSpace(rec.proc.Output()), rec.Error == "" && rec.Exit == 0
}

// end waits for a trigger to end; with interrupt it presses Ctrl-C first.
// A command that still doesn't end is cut off with its connection.
func (e *Env) end(rec *CommandRecord, timeout time.Duration, interrupt bool) int {
	p := rec.proc
	if p == nil {
		return -1
	}
	if interrupt && p.Running() {
		rec.Interrupted = true
		p.Interrupt()
		if !p.Wait(context.Background(), 2*time.Second) {
			p.Interrupt()
		}
		timeout = 3 * time.Second
	}
	if !p.Wait(e.ctx, timeout) {
		rec.Interrupted = true
		p.Interrupt()
		if !p.Wait(context.Background(), 2*time.Second) {
			p.Kill()
			p.Wait(context.Background(), 3*time.Second)
		}
	}
	rec.settle()
	return rec.Exit
}

// claim waits for the request a trigger raised and records it under role.
func (e *Env) claim(r *Result, role string, since time.Time, timeout time.Duration, match func(*Request) bool) *RequestRecord {
	req := e.approver.Claim(e.ctx, timeout, match)
	if req == nil {
		return nil
	}
	rec := &RequestRecord{Role: role, TriggerAt: since, req: req}
	r.Requests = append(r.Requests, rec)
	rec.refresh(e.approver)
	ms := rec.req.First.Sub(since).Milliseconds()
	e.note(r, "request %s (%s, code %s) after %d ms: %q", short(req.Ask.ID), req.Ask.Kind, req.Code, ms, req.Ask.Title)
	return rec
}

// claimFrom waits for the request a running trigger raises: until it
// comes, the time is up, or the trigger ends without one (a command that
// fails at once isn't waited for). Without a request, missing says which.
func (e *Env) claimFrom(r *Result, role string, trig *CommandRecord, timeout time.Duration, match func(*Request) bool) (q *RequestRecord, missing string) {
	since := trig.proc.Started()
	for deadline := time.Now().Add(timeout); q == nil && time.Now().Before(deadline) && trig.proc.Running() && e.ctx.Err() == nil; {
		q = e.claim(r, role, since, 300*time.Millisecond, match)
	}
	if q == nil {
		// One more look: a request may come with the command's end.
		q = e.claim(r, role, since, 300*time.Millisecond, match)
	}
	switch {
	case q != nil:
		return q, ""
	case trig.proc.Running():
		return nil, "none within " + timeout.String()
	}
	trig.settle()
	missing = fmt.Sprintf("none: the command ended after %d ms with exit %d", trig.DurationMs, trig.Exit)
	if said := firstLine(outputOf(trig)); said != "" {
		missing += " (" + said + ")"
	}
	return nil, missing
}

func short(id string) string {
	if len(id) > 8 {
		return id[:8]
	}
	return id
}

// refresh copies the request's state into its record.
func (q *RequestRecord) refresh(a *Approver) {
	s := a.Snapshot(q.req)
	ask := s.Ask
	q.ID, q.Kind, q.Title, q.Detail, q.Code = ask.ID, ask.Kind, ask.Title, ask.Detail, s.Code
	q.Secret, q.Grantable, q.RequestedBy = ask.Secret, ask.Grantable, ask.RequestedBy
	q.Requester, q.Evidence, q.Issued, q.Expires = ask.Requester, ask.Evidence, ask.Issued, ask.Expires
	q.Received, q.Decision, q.Statuses = s.Received, s.Sent, s.Statuses
	if q.Statuses == nil {
		q.Statuses = []Status{}
	}
	q.Final = nil
	if f := final(&s); f != nil {
		c := *f
		q.Final = &c
	}
	if s.Picture != nil && q.Picture == nil {
		q.Picture = &PictureRecord{At: s.Picture.At, Route: s.Picture.Route, Taken: s.Picture.Taken,
			JPEGBytes: len(s.Picture.JPEG), FrameBytes: s.Picture.FrameBytes, jpeg: s.Picture.JPEG}
	}
	ms := func(from, to time.Time) *int64 {
		v := to.Sub(from).Milliseconds()
		return &v
	}
	q.Timings = Timings{Detect: ms(q.TriggerAt, s.First)}
	if q.Picture != nil {
		q.Timings.Picture = ms(q.TriggerAt, q.Picture.At)
	}
	if q.Final != nil {
		q.Timings.Total = ms(q.TriggerAt, q.Final.At)
		if q.Decision != nil {
			q.Timings.Act = ms(q.Decision.At, q.Final.At)
		}
	}
}

// picture waits for the request's picture of the screen: the rig decides
// only after it, so every record has one where the JetKVM takes one.
func (e *Env) picture(r *Result, q *RequestRecord) {
	if !e.approver.WaitPicture(e.ctx, q.req, e.cfg.Timing.Picture) {
		e.note(r, "no picture of the screen within %v", e.cfg.Timing.Picture)
	}
	q.refresh(e.approver)
}

// decide sends the rig's answer and waits for the final state.
func (e *Env) decide(r *Result, q *RequestRecord, ans Answer, timeout time.Duration) *Status {
	what := "deny"
	switch {
	case ans.Approve && ans.Secret != "":
		what = "approve with the wrong password"
	case ans.Approve && ans.Grant:
		what = "approve for 10 minutes"
	case ans.Approve:
		what = "approve"
	}
	if err := e.approver.Decide(q.req, ans); err != nil {
		r.fail("sending the decision for %s: %v", short(q.ID), err)
		return nil
	}
	e.note(r, "decision sent for %s: %s", short(q.ID), what)
	return e.final(r, q, timeout)
}

// final waits for a request's final state.
func (e *Env) final(r *Result, q *RequestRecord, timeout time.Duration) *Status {
	s := e.approver.WaitFinal(e.ctx, q.req, timeout)
	q.refresh(e.approver)
	if s == nil {
		e.note(r, "no final state for %s within %v", short(q.ID), timeout)
		return nil
	}
	note := ""
	if s.Note != "" {
		note = fmt.Sprintf(" (%s)", s.Note)
	}
	e.note(r, "%s is %s%s", short(q.ID), s.State, note)
	return s
}

// expect checks a request's final state and note.
func (e *Env) expect(r *Result, s *Status, state, notePart string) bool {
	got, note := "none", ""
	if s != nil {
		got, note = s.State, s.Note
	}
	ok := r.check("final state", got == state, got, state)
	if notePart != "" {
		ok = r.check("the broker's note", strings.Contains(note, notePart), note, "…"+notePart+"…") && ok
	}
	return ok
}

// wrongPassword is the answer for a kind that takes a password, once per
// kind and run; ok is false when it was used already.
func (e *Env) wrongPassword(kind string) (Answer, bool) {
	if e.wrongUsed[kind] {
		return Answer{}, false
	}
	e.wrongUsed[kind] = true
	return Answer{Approve: true, Secret: WrongPassword}, true
}

// runSimple runs a Simple scenario.
func (e *Env) runSimple(s *Simple, r *Result) {
	t := e.cfg.Timing
	marker := e.marker(strings.ReplaceAll(r.Scenario, "-", ""))
	trig := e.trigger(r, s.Trigger(e, marker))
	if trig.proc == nil {
		r.fail("the trigger didn't start: %s", trig.Error)
		return
	}
	title := s.Title(marker)
	q, missing := e.claimFrom(r, "primary", trig, t.Detect, func(q *Request) bool { return q.Ask.Title == title })
	if q == nil {
		r.check("request received", false, missing, s.Kind)
		e.end(trig, time.Second, true)
		return
	}
	r.check("request kind", q.Kind == s.Kind, q.Kind, s.Kind)
	e.picture(r, q)
	var st *Status
	switch s.Answer {
	case "approve":
		st = e.decide(r, q, Answer{Approve: true}, t.Final)
	case "deny":
		st = e.decide(r, q, Answer{}, t.Final)
	default:
		left := time.Until(time.Unix(q.Expires, 0)) + 6*time.Second
		e.note(r, "left to expire (%v)", left.Round(time.Second))
		st = e.final(r, q, left)
	}
	e.expect(r, st, s.WantState, s.WantNote)
	exit := e.end(trig, t.Exit, s.Interrupt)
	if s.WantExit < 0 {
		r.check("the command's exit status", exit != 0, fmt.Sprint(exit), "not 0")
	} else {
		r.check("the command's exit status", exit == s.WantExit, fmt.Sprint(exit), fmt.Sprint(s.WantExit))
	}
}

// screenCheck takes a picture of the remote screen for the record: a
// confirm of the rig's own, denied once its picture came.
func (e *Env) screenCheck(r *Result, label string) {
	if e.pre["remote"] != "yes" {
		return
	}
	marker := e.marker("screen")
	question := fmt.Sprintf("%s: picture of the screen, %s", marker, label)
	trig := e.trigger(r, e.cmd.Confirm(question, 10))
	if trig.proc == nil {
		return
	}
	q, _ := e.claimFrom(r, "screen-check", trig, e.cfg.Timing.Detect, func(q *Request) bool { return q.Ask.Title == question })
	if q == nil {
		e.end(trig, time.Second, true)
		return
	}
	e.picture(r, q)
	e.decide(r, q, Answer{}, e.cfg.Timing.Final)
	e.end(trig, e.cfg.Timing.Exit, false)
}

// Run runs the configured scenarios and returns the report. The report is
// complete also when ctx ends early: what the run changed is put back first.
func Run(ctx context.Context, cfg Config, approver *Approver, runner Runner) (*Report, error) {
	if cfg.Repeat < 1 {
		cfg.Repeat = 1
	}
	all := Scenarios()
	byID := map[string]*Scenario{}
	for _, s := range all {
		byID[s.ID] = s
	}
	var chosen []*Scenario
	for _, id := range cfg.Scenarios {
		s := byID[id]
		if s == nil {
			return nil, fmt.Errorf("no scenario %q (there are: %s)", id, strings.Join(ScenarioIDs(), ", "))
		}
		chosen = append(chosen, s)
	}
	if len(chosen) == 0 {
		return nil, errors.New("no scenarios: name some with --scenarios, or pass --all")
	}
	// The lock screen stays locked: nothing can follow it.
	sort.SliceStable(chosen, func(i, j int) bool { return chosen[i].ID != lockScreenID && chosen[j].ID == lockScreenID })

	e := &Env{ctx: ctx, cfg: cfg, cmd: cfg.Commands, approver: approver, runner: runner, nonce: wire.RandomID()[:6],
		wrongUsed: map[string]bool{}, pre: map[string]string{}}
	e.report = newReport(e)
	// Without the remote Mac's facts every scenario would skip for a wrong
	// reason (an SSH login refused looks like "nobody at the console").
	if !e.preflight() {
		return e.report, fmt.Errorf("can't run commands on the remote Mac: %s", firstLine(e.report.Preflight.Command.Error, "no answer"))
	}

	for i := 1; i <= cfg.Repeat && ctx.Err() == nil; i++ {
		if i > 1 && cfg.Between != nil {
			cfg.Between(i)
		}
		for _, s := range chosen {
			if ctx.Err() != nil {
				break
			}
			e.report.Results = append(e.report.Results, e.runScenario(s, i))
		}
	}
	// Put back what the run changed, whatever ended it.
	e.ctx = context.WithoutCancel(ctx)
	e.restore()
	if cfg.CollectLogs {
		e.collectLogs()
	}
	e.cleanup()
	e.report.finish(e, ctx.Err() != nil)
	return e.report, nil
}

func (e *Env) runScenario(s *Scenario, iteration int) *Result {
	r := &Result{Scenario: s.ID, Title: s.Title, About: s.About, Iteration: iteration, Started: time.Now()}
	e.logf("%s (%s)", s.ID, s.Title)
	for _, pre := range s.Pre {
		if reason := pre(e, r); reason != "" {
			r.skip = reason
			break
		}
	}
	if r.skip == "" {
		if s.Simple != nil {
			e.runSimple(s.Simple, r)
		} else {
			s.Run(e, r)
		}
	}
	r.Ended = time.Now()
	e.settleResult(r)
	if e.ctx.Err() != nil {
		// Its waits were cut short: what it says may be the interrupt's doing.
		r.Note = strings.TrimPrefix(r.Note+"; the run was interrupted during this scenario", "; ")
	}
	e.logf("  %s%s", r.Outcome, map[bool]string{true: ": " + r.Note, false: ""}[r.Note != ""])
	return r
}

// settleResult works out a result's outcome and note from its checks.
func (e *Env) settleResult(r *Result) {
	for _, c := range r.Commands {
		c.settle()
	}
	for _, q := range r.Requests {
		q.refresh(e.approver)
		if q.Evidence != nil && q.Evidence.Display != nil && r.Display == nil {
			d := *q.Evidence.Display
			r.Display = &d
		}
	}
	var failed []string
	for _, c := range r.Checks {
		if !c.OK {
			text := c.Name
			if c.Want != "" || c.Got != "" {
				text += fmt.Sprintf(": got %q, want %q", c.Got, c.Want)
			}
			failed = append(failed, text)
		}
	}
	switch {
	case len(failed) > 0:
		// A failed check outranks a skip: a scenario that got as far as a
		// finding reports it.
		r.Outcome = Failed
		r.Note = strings.Join(failed, "; ")
		if r.skip != "" {
			r.Note += "; then skipped: " + r.skip
		}
	case r.skip != "":
		r.Outcome, r.Note = Skipped, r.skip
	default:
		r.Outcome = Passed
		// The broker's own words first, then what the scenario adds.
		if p := r.primary(); p != nil && p.Final != nil && p.Final.Note != "" {
			if r.Note != "" {
				r.Note = p.Final.Note + "; " + r.Note
			} else {
				r.Note = p.Final.Note
			}
		}
	}
}

// preflight reads the remote Mac's state once; false when it couldn't.
func (e *Env) preflight() bool {
	r := &Result{Scenario: "preflight"}
	out, ok := e.util(r, e.cmd.Preflight())
	e.report.Preflight.Command = r.Commands[0]
	if !ok {
		e.report.Warnings = append(e.report.Warnings, "the preflight on the remote Mac failed: "+firstLine(r.Commands[0].Error, out))
		return false
	}
	for _, line := range strings.Split(out, "\n") {
		if k, v, found := strings.Cut(strings.TrimSpace(line), "="); found {
			e.pre[k] = v
		}
	}
	if e.cmd.Op == "" {
		e.cmd.Op = e.pre["op"]
	}
	e.report.Preflight.Facts = e.pre
	e.logf("remote Mac: user %s, console %s, macOS %s, blitzkvm-remote %s, sudo approvals %s, op %s", e.pre["user"], e.pre["console"],
		e.pre["macos"], e.pre["remote"], e.pre["sudo"], firstLine(e.pre["op"], "not found"))
	return true
}

func firstLine(candidates ...string) string {
	for _, c := range candidates {
		if c = strings.TrimSpace(c); c != "" {
			line, _, _ := strings.Cut(c, "\n")
			return line
		}
	}
	return ""
}

// restore puts back what scenarios changed: the Keep 1Password Running
// switch, and 1Password itself, which ends running (and so locked) when it
// ran at the start.
func (e *Env) restore() {
	r := &Result{Scenario: "restore"}
	if e.keepOriginal != "" {
		e.util(r, e.cmd.KeepRunningWrite(e.keepOriginal))
		e.report.Restored = append(e.report.Restored, "Keep 1Password Running set back to "+e.keepOriginal)
	}
	if e.onePassAtStart == "yes" {
		if out, _ := e.util(r, e.cmd.OnePasswordRunning()); out == "no" {
			out, _ = e.util(r, e.cmd.StartOnePassword())
			if out == "yes" {
				e.report.Restored = append(e.report.Restored, "1Password started again: it is locked")
			} else {
				e.report.Warnings = append(e.report.Warnings, "1Password ran before the run and couldn't be started again: open it on the remote Mac")
			}
		}
	}
	e.report.Housekeeping = append(e.report.Housekeeping, r.Commands...)
}

// cleanup removes every file the rig copied to the remote Mac.
func (e *Env) cleanup() {
	if e.workDir == "" {
		return
	}
	r := &Result{Scenario: "cleanup"}
	if _, ok := e.util(r, e.cmd.RemoveFiles(e.workDir, e.files)); ok {
		e.report.Restored = append(e.report.Restored, fmt.Sprintf("removed the rig's %d files and %s on the remote Mac", len(e.files), e.workDir))
	} else {
		e.report.Warnings = append(e.report.Warnings, "the rig's files on the remote Mac may be left in "+e.workDir+": "+firstLine(r.Commands[0].Error, outputOf(r.Commands[0])))
	}
	e.report.Housekeeping = append(e.report.Housekeeping, r.Commands...)
}

func outputOf(c *CommandRecord) string {
	var parts []string
	for _, l := range c.Output {
		parts = append(parts, l.Text)
	}
	return strings.Join(parts, "\n")
}
