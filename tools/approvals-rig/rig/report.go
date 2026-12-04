package rig

import (
	"bytes"
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"html/template"
	"image/jpeg"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// KeyWarning is said when the rig enrolls and in every report.
const KeyWarning = "While the test rig is on the JetKVM's roster, its key (a file on this Mac, protected only by the file's permissions) " +
	"can approve sudo and confirm requests on the remote Mac and answer its screen prompts. " +
	"After the run: `approvals-rig leave`, then Revoke the approver in BlitzKVM › Settings › Approvals."

// PictureRecord is a request's picture of the screen in the report.
type PictureRecord struct {
	At    time.Time `json:"at"`
	Route Route     `json:"route"`
	Taken int64     `json:"taken"`
	// File is the JPEG as the JetKVM sent it; Marked is a copy, twice the
	// size, with the reported window and the click points drawn on it.
	File       string `json:"file"`
	Marked     string `json:"marked,omitempty"`
	Width      int    `json:"width"`
	Height     int    `json:"height"`
	JPEGBytes  int    `json:"jpegBytes"`
	FrameBytes int    `json:"frameBytes"`
	Marks      []Mark `json:"marks,omitempty"`

	jpeg, marked []byte
}

// Report is a run's record: report.json holds exactly this.
type Report struct {
	Version int       `json:"version"`
	Tool    string    `json:"tool"`
	Started time.Time `json:"started"`
	Ended   time.Time `json:"ended"`
	// Aborted: the run was interrupted; what it changed was still put back.
	Aborted bool   `json:"aborted,omitempty"`
	Warning string `json:"warning"`
	Rig     struct {
		Name string `json:"name"`
		ID   string `json:"id"`
	} `json:"rig"`
	Broker struct {
		ID     string `json:"id"`
		Name   string `json:"name,omitempty"`
		Direct string `json:"direct,omitempty"`
		Relay  string `json:"relay,omitempty"`
		Seq    uint64 `json:"rosterSeq"`
	} `json:"broker"`
	Targets []struct {
		ID   string `json:"id"`
		Name string `json:"name"`
	} `json:"targets"`
	Remote string `json:"remote"`
	// Run names this run's requests (their titles carry it).
	Run string `json:"run"`
	// WrongPassword is what the JetKVM typed where a password was asked
	// for. It is no one's password.
	WrongPassword string `json:"wrongPassword"`
	Preflight     struct {
		Facts   map[string]string `json:"facts,omitempty"`
		Command *CommandRecord    `json:"command,omitempty"`
	} `json:"preflight"`
	Channels      []ChannelEvent `json:"channels"`
	Results       []*Result      `json:"results"`
	LogCollection *Result        `json:"logCollection,omitempty"`
	// Unexpected are requests that weren't the rig's own (someone else's
	// sudo, another app's prompt): recorded, never answered.
	Unexpected   []*RequestRecord `json:"unexpected,omitempty"`
	Problems     []string         `json:"problems,omitempty"`
	Warnings     []string         `json:"warnings,omitempty"`
	Restored     []string         `json:"restored,omitempty"`
	Housekeeping []*CommandRecord `json:"housekeeping,omitempty"`
	Logs         []*LogFile       `json:"logs,omitempty"`
	Summary      struct {
		Passed  int `json:"passed"`
		Failed  int `json:"failed"`
		Skipped int `json:"skipped"`
	} `json:"summary"`
}

func newReport(e *Env) *Report {
	rep := &Report{Version: 1, Tool: "approvals-rig", Started: time.Now(), Warning: KeyWarning, Remote: e.runner.Describe(),
		Run: e.nonce, WrongPassword: WrongPassword, Results: []*Result{}}
	id := e.approver.id
	rep.Rig.Name, rep.Rig.ID = id.Name, id.ID()
	rep.Broker.ID, rep.Broker.Name, rep.Broker.Direct, rep.Broker.Relay = id.Broker.ID, id.BrokerName, id.Direct, id.Relay
	return rep
}

// finish completes the report once the run is over.
func (rep *Report) finish(e *Env, aborted bool) {
	rep.Ended, rep.Aborted = time.Now(), aborted
	if roster, _, _ := e.approver.Roster(); roster != nil {
		rep.Broker.Seq = roster.Seq
		for _, t := range roster.Targets {
			rep.Targets = append(rep.Targets, struct {
				ID   string `json:"id"`
				Name string `json:"name"`
			}{t.ID, t.Name})
		}
	}
	results := rep.Results
	if rep.LogCollection != nil {
		results = append(results[:len(results):len(results)], rep.LogCollection)
	}
	for _, r := range results {
		// Statuses that came after the scenario ended (a "done" the target
		// corrected later) belong in its record too.
		for _, q := range r.Requests {
			q.refresh(e.approver)
		}
	}
	for _, r := range rep.Results {
		switch r.Outcome {
		case Passed:
			rep.Summary.Passed++
		case Failed:
			rep.Summary.Failed++
		default:
			rep.Summary.Skipped++
		}
	}
	for _, q := range e.approver.unclaimed() {
		rec := &RequestRecord{Role: "unexpected", TriggerAt: q.First, req: q}
		rec.refresh(e.approver)
		rec.Timings = Timings{}
		rep.Unexpected = append(rep.Unexpected, rec)
	}
	rep.Channels = e.approver.Events()
	rep.Problems = e.approver.Problems()
}

// InsideRepository reports whether dir is in a git checkout: a report has
// the owner's addresses and pictures of their screen, and never goes there.
func InsideRepository(dir string) bool {
	dir, err := filepath.Abs(dir)
	if err != nil {
		return false
	}
	for {
		if _, err := os.Stat(filepath.Join(dir, ".git")); err == nil {
			return true
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return false
		}
		dir = parent
	}
}

// DefaultOut is a new folder for a report, outside any repository.
func DefaultOut(now time.Time) (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, "Backups", "blitzkvm", "approvals-rig", now.Format("2006-01-02-150405")), nil
}

// Write saves the report into dir: report.json, the pictures, the logs
// and index.html.
func (rep *Report) Write(dir string) error {
	if InsideRepository(dir) {
		return fmt.Errorf("%s is inside a git repository: reports hold addresses and pictures of the screen, and stay out of it", dir)
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	n := 0
	save := func(scenario string, iteration int, q *RequestRecord) error {
		p := q.Picture
		if p == nil || p.jpeg == nil {
			return nil
		}
		n++
		base := fmt.Sprintf("%02d-%s-%s-%s", n, scenario, q.Role, short(q.ID))
		if iteration > 1 {
			base = fmt.Sprintf("%02d-%s.%d-%s-%s", n, scenario, iteration, q.Role, short(q.ID))
		}
		p.File = base + ".jpg"
		if err := os.WriteFile(filepath.Join(dir, p.File), p.jpeg, 0o600); err != nil {
			return err
		}
		if cfg, err := jpeg.DecodeConfig(bytes.NewReader(p.jpeg)); err == nil {
			p.Width, p.Height = cfg.Width, cfg.Height
		}
		if q.req == nil || q.Evidence == nil || q.Evidence.Display == nil {
			return nil
		}
		p.Marks = marksFor(&q.req.Ask)
		if len(p.Marks) == 0 {
			return nil
		}
		marked, err := annotate(p.jpeg, *q.Evidence.Display, p.Marks)
		if err != nil {
			return nil // the picture itself is saved
		}
		p.marked, p.Marked = marked, base+"-marked.jpg"
		return os.WriteFile(filepath.Join(dir, p.Marked), marked, 0o600)
	}
	results := rep.Results
	if rep.LogCollection != nil {
		results = append(results[:len(results):len(results)], rep.LogCollection)
	}
	for _, r := range results {
		for _, q := range r.Requests {
			if err := save(r.Scenario, r.Iteration, q); err != nil {
				return err
			}
		}
	}
	for _, q := range rep.Unexpected {
		if err := save("unexpected", 1, q); err != nil {
			return err
		}
	}
	for _, f := range rep.Logs {
		var b strings.Builder
		for _, l := range f.lines {
			b.WriteString(l.text)
			b.WriteByte('\n')
		}
		if err := os.WriteFile(filepath.Join(dir, f.File), []byte(b.String()), 0o600); err != nil {
			return err
		}
	}
	data, err := json.MarshalIndent(rep, "", "  ")
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(dir, "report.json"), data, 0o600); err != nil {
		return err
	}
	page, err := rep.HTML()
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, "index.html"), page, 0o600)
}

//go:embed report.html.tmpl
var reportTemplate string

// HTML renders the report as one page that needs nothing else: styles,
// script and pictures are in it.
func (rep *Report) HTML() ([]byte, error) {
	ms := func(v *int64) string {
		if v == nil {
			return "–"
		}
		if *v >= 10000 {
			return fmt.Sprintf("%.1f s", float64(*v)/1000)
		}
		return fmt.Sprintf("%d ms", *v)
	}
	funcs := template.FuncMap{
		"ms":    ms,
		"clock": func(t time.Time) string { return t.Format("15:04:05.000") },
		"day":   func(t time.Time) string { return t.Format("2006-01-02 15:04:05 MST") },
		"since": func(from, to time.Time) string {
			if from.IsZero() || to.IsZero() {
				return "–"
			}
			return fmt.Sprintf("%+d ms", to.Sub(from).Milliseconds())
		},
		"took": func(from, to time.Time) string { return to.Sub(from).Round(time.Second).String() },
		"data": func(b []byte) template.URL {
			return template.URL("data:image/jpeg;base64," + base64.StdEncoding.EncodeToString(b))
		},
		"jpeg":   func(p *PictureRecord) []byte { return p.jpeg },
		"marked": func(p *PictureRecord) []byte { return p.marked },
		"anchor": func(r *Result) string { return fmt.Sprintf("%s-%d", r.Scenario, r.Iteration) },
		"primary": func(r *Result) *RequestRecord {
			if p := r.primary(); p != nil {
				return p
			}
			return &RequestRecord{}
		},
		"size": func(r *Result) string {
			if r.Display == nil {
				return "–"
			}
			return fmt.Sprintf("%.0f×%.0f", r.Display.W, r.Display.H)
		},
		"lines": func(lines []Line) string {
			var b strings.Builder
			for _, l := range lines {
				b.WriteString(l.At.Format("15:04:05.000  "))
				b.WriteString(l.Text)
				b.WriteByte('\n')
			}
			return b.String()
		},
		"json": func(v any) string {
			data, _ := json.MarshalIndent(v, "", "  ")
			return string(data)
		},
		"join": strings.Join,
	}
	t, err := template.New("report").Funcs(funcs).Parse(reportTemplate)
	if err != nil {
		return nil, err
	}
	var out bytes.Buffer
	if err := t.Execute(&out, rep); err != nil {
		return nil, err
	}
	if bytes.Contains(out.Bytes(), []byte("ZgotmplZ")) {
		return nil, errors.New("the report's template dropped a value it took for unsafe")
	}
	return out.Bytes(), nil
}

// ExitCode is the run's exit status: 0 when nothing failed.
func (rep *Report) ExitCode() int {
	if rep.Summary.Failed > 0 || rep.Aborted {
		return 1
	}
	return 0
}
