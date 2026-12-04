package rig

import (
	"strings"
	"time"
)

// LogFile is one of the remote Mac's logs, cut to the run's time.
type LogFile struct {
	Name  string `json:"name"`
	File  string `json:"file"`
	Lines int    `json:"lines"`

	lines []logLine
}

type logLine struct {
	at   time.Time
	text string
}

// collectLogs reads the remote daemon's and agent's logs for the time of
// the run. They are root's: the rig runs sudo over SSH and approves that
// sudo itself, a request like any other.
func (e *Env) collectLogs() {
	r := &Result{Scenario: "collect-logs", Title: "the remote daemon's logs", Iteration: 1, Started: time.Now(),
		About: "sudo tail of " + remoteLog + " and " + remoteAgentLog + ", approved by the rig itself."}
	defer func() {
		r.Ended = time.Now()
		e.settleResult(r)
		e.report.LogCollection = r
	}()
	if reason := needSudo(e, r); reason != "" {
		r.skip = reason + ": the logs are root's, and the rig has no other way to them"
		return
	}
	marker := e.marker("logs")
	trig := e.trigger(r, e.cmd.CollectLogs(marker))
	if trig.proc == nil {
		r.fail("the trigger didn't start: %s", trig.Error)
		return
	}
	q, missing := e.claimFrom(r, "primary", trig, e.cfg.Timing.Detect, func(q *Request) bool { return q.Ask.Title == LogsTitle(marker) })
	if q == nil {
		r.check("request received", false, missing, "sudo")
		e.end(trig, time.Second, true)
		return
	}
	e.expect(r, e.decide(r, q, Answer{Approve: true}, e.cfg.Timing.Final), "done", "")
	e.end(trig, e.cfg.Timing.Utility, false)
	e.report.Logs = parseLogs(trig.proc.Lines(), e.report.Started.Add(-5*time.Second), time.Now().Add(5*time.Second))
	for _, f := range e.report.Logs {
		e.logf("  %s: %d lines from the run's time", f.Name, f.Lines)
	}
	// Each scenario gets the lines of its own time.
	for _, res := range e.report.Results {
		for _, f := range e.report.Logs {
			prefix := ""
			if f.Name != "remote.log" {
				prefix = "[agent] "
			}
			for _, l := range f.lines {
				// The log's clock has whole seconds.
				if !l.at.Before(res.Started.Add(-time.Second).Truncate(time.Second)) && !l.at.After(res.Ended.Add(time.Second)) {
					res.RemoteLog = append(res.RemoteLog, prefix+l.text)
				}
			}
		}
	}
}

// parseLogs splits tail's output of several files ("==> file <==") and
// keeps the lines whose time is within the run. A line without a time (a
// script's output in the log) goes with the line before it.
func parseLogs(lines []Line, from, to time.Time) []*LogFile {
	var files []*LogFile
	var current *LogFile
	keep, at := false, time.Time{}
	for _, l := range lines {
		text := l.Text
		if name, ok := strings.CutPrefix(text, "==> "); ok && strings.HasSuffix(name, " <==") {
			name = strings.TrimSuffix(name, " <==")
			name = name[strings.LastIndex(name, "/")+1:]
			current = &LogFile{Name: name, File: name}
			files = append(files, current)
			keep = false
			continue
		}
		if current == nil {
			continue // sudo's own lines before tail's
		}
		if stamp, _, ok := strings.Cut(text, " "); ok {
			if t, err := time.Parse(time.RFC3339, stamp); err == nil {
				at = t
				keep = !t.Before(from) && !t.After(to)
			}
		}
		if keep {
			current.lines = append(current.lines, logLine{at: at, text: text})
			current.Lines++
		}
	}
	return files
}
