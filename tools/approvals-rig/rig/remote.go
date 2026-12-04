package rig

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Cmd is one command on the remote Mac.
type Cmd struct {
	// Name says what it is for (the log, the report, and tests' fake remote).
	Name string
	// Script is run by /bin/sh on the remote Mac.
	Script string
	// Args are the values in Script that vary, by name (tests' fake remote
	// reads them; every value is part of Script).
	Args map[string]string
	// PTY runs it in a terminal: sudo wants one, and a command in one ends
	// when the connection does.
	PTY bool
	// Stdin is sent to it (never with PTY).
	Stdin []byte
}

// Line is one line of a command's output and when it came.
type Line struct {
	At   time.Time `json:"at"`
	Text string    `json:"text"`
}

// startMarker is printed on the remote Mac right before the script runs:
// when it arrives is when the trigger started, without the time SSH took.
const startMarker = "RIG-START"

// Proc is a started command.
type Proc struct {
	Cmd Cmd

	mu        sync.Mutex
	started   time.Time
	lines     []Line
	exit      int
	err       error
	ended     time.Time
	done      chan struct{}
	changed   chan struct{}
	marked    chan struct{} // closed when the start marker came
	markOnce  sync.Once
	interrupt func()
	kill      func()
}

func newProc(c Cmd) *Proc {
	return &Proc{Cmd: c, started: time.Now(), done: make(chan struct{}), changed: make(chan struct{}),
		marked: make(chan struct{}), exit: -1}
}

// mark notes that the script starts now.
func (p *Proc) mark() {
	p.markOnce.Do(func() {
		p.mu.Lock()
		p.started = time.Now()
		p.mu.Unlock()
		close(p.marked)
	})
}

// WaitStarted waits until the script started on the remote Mac (or the
// command ended without getting there).
func (p *Proc) WaitStarted(ctx context.Context, timeout time.Duration) {
	t := time.NewTimer(timeout)
	defer t.Stop()
	select {
	case <-p.marked:
	case <-p.done:
	case <-t.C:
	case <-ctx.Done():
	}
}

func (p *Proc) addLine(text string) {
	text = strings.TrimRight(text, "\r")
	if text == startMarker {
		p.mark()
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	p.lines = append(p.lines, Line{At: time.Now(), Text: text})
	close(p.changed)
	p.changed = make(chan struct{})
}

func (p *Proc) finish(exit int, err error) {
	p.mu.Lock()
	p.exit, p.err, p.ended = exit, err, time.Now()
	p.mu.Unlock()
	close(p.done)
}

// Started is when the script started on the remote Mac.
func (p *Proc) Started() time.Time {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.started
}

// Done is closed once the command ended.
func (p *Proc) Done() <-chan struct{} { return p.done }

// Running reports whether the command hasn't ended.
func (p *Proc) Running() bool {
	select {
	case <-p.done:
		return false
	default:
		return true
	}
}

// Wait waits for the command to end; false when it didn't in time.
func (p *Proc) Wait(ctx context.Context, timeout time.Duration) bool {
	t := time.NewTimer(timeout)
	defer t.Stop()
	select {
	case <-p.done:
		return true
	case <-t.C:
	case <-ctx.Done():
	}
	return false
}

// Exit is the command's exit status (-1 while it runs or when it couldn't
// be run), and why it couldn't.
func (p *Proc) Exit() (int, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.exit, p.err
}

// Ended is when the command ended.
func (p *Proc) Ended() time.Time {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.ended
}

// Lines are the output lines so far.
func (p *Proc) Lines() []Line {
	p.mu.Lock()
	defer p.mu.Unlock()
	return append([]Line(nil), p.lines...)
}

// Output is the output so far as text.
func (p *Proc) Output() string {
	var b strings.Builder
	for _, l := range p.Lines() {
		b.WriteString(l.Text)
		b.WriteByte('\n')
	}
	return b.String()
}

// WaitLine waits for an output line that starts with prefix.
func (p *Proc) WaitLine(ctx context.Context, timeout time.Duration, prefix string) (Line, bool) {
	t := time.NewTimer(timeout)
	defer t.Stop()
	for {
		p.mu.Lock()
		for _, l := range p.lines {
			if strings.HasPrefix(l.Text, prefix) {
				p.mu.Unlock()
				return l, true
			}
		}
		changed := p.changed
		p.mu.Unlock()
		select {
		case <-changed:
		case <-p.done:
			// One more look: the last lines come with the end.
			for _, l := range p.Lines() {
				if strings.HasPrefix(l.Text, prefix) {
					return l, true
				}
			}
			return Line{}, false
		case <-t.C:
			return Line{}, false
		case <-ctx.Done():
			return Line{}, false
		}
	}
}

// Interrupt presses Ctrl-C in the command's terminal (a signal where it
// has none).
func (p *Proc) Interrupt() {
	if p.interrupt != nil && p.Running() {
		p.interrupt()
	}
}

// Kill ends the command: the connection closes, and with a terminal the
// remote process gets a hangup.
func (p *Proc) Kill() {
	if p.kill != nil && p.Running() {
		p.kill()
	}
}

// Runner runs commands on the remote Mac.
type Runner interface {
	Start(ctx context.Context, c Cmd) (*Proc, error)
	// Describe names the remote for the report.
	Describe() string
	Close() error
}

// shellQuote quotes s for a POSIX shell.
func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// pump reads a command's output into its lines.
func pump(p *Proc, r io.Reader, wg *sync.WaitGroup) {
	defer wg.Done()
	scanner := bufio.NewScanner(r)
	scanner.Buffer(make([]byte, 64<<10), 4<<20)
	for scanner.Scan() {
		p.addLine(scanner.Text())
	}
}

// supervise starts cmd with its output going to p and finishes p when it ends.
func supervise(p *Proc, cmd *exec.Cmd) error {
	out, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	cmd.Stderr = cmd.Stdout
	if err := cmd.Start(); err != nil {
		return err
	}
	var wg sync.WaitGroup
	wg.Add(1)
	go pump(p, out, &wg)
	go func() {
		wg.Wait()
		err := cmd.Wait()
		var exitErr *exec.ExitError
		switch {
		case err == nil:
			p.finish(0, nil)
		case errors.As(err, &exitErr):
			p.finish(exitErr.ExitCode(), nil)
		default:
			p.finish(-1, err)
		}
	}()
	return nil
}

// SSHRunner runs commands with the system's ssh: the owner's own keys,
// agent, configuration and known hosts apply, and the rig holds none of them.
type SSHRunner struct {
	// Dest is user@host, as ssh takes it.
	Dest string
	// Binary is the ssh to run ("ssh").
	Binary string
	// One connection carries every command (ControlMaster), so a trigger
	// doesn't wait for a login each time.
	control string
}

// NewSSHRunner prepares a runner for dest; nothing connects yet.
func NewSSHRunner(dest string) (*SSHRunner, error) {
	if dest == "" || strings.HasPrefix(dest, "-") || strings.ContainsAny(dest, " \t\n") {
		return nil, fmt.Errorf("--ssh wants user@host, not %q", dest)
	}
	// A short path: a control socket's is limited to about 100 bytes.
	dir, err := os.MkdirTemp("", "rig-ssh")
	if err != nil {
		return nil, err
	}
	return &SSHRunner{Dest: dest, Binary: "ssh", control: filepath.Join(dir, "c")}, nil
}

func (s *SSHRunner) Describe() string { return "ssh " + s.Dest }

func (s *SSHRunner) args(c Cmd) []string {
	args := []string{"-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=15",
		"-o", "ControlMaster=auto", "-o", "ControlPath=" + s.control, "-o", "ControlPersist=60"}
	if c.PTY {
		args = append(args, "-tt")
	} else {
		args = append(args, "-T")
	}
	// The remote login shell parses one string: sh runs the script, whatever
	// that shell is.
	return append(args, s.Dest, "--", "/bin/sh -c "+shellQuote("echo "+startMarker+"; "+c.Script))
}

func (s *SSHRunner) Start(ctx context.Context, c Cmd) (*Proc, error) {
	if c.PTY && c.Stdin != nil {
		return nil, errors.New("a command in a terminal takes no stdin")
	}
	cmd := exec.Command(s.Binary, s.args(c)...)
	p := newProc(c)
	var stdin io.WriteCloser
	switch {
	case c.PTY:
		// Kept open: what is written here is typed in the remote terminal.
		var err error
		if stdin, err = cmd.StdinPipe(); err != nil {
			return nil, err
		}
	case c.Stdin != nil:
		cmd.Stdin = strings.NewReader(string(c.Stdin))
	}
	if err := supervise(p, cmd); err != nil {
		return nil, fmt.Errorf("ssh: %w", err)
	}
	p.interrupt = func() {
		if stdin != nil {
			_, _ = stdin.Write([]byte{3}) // Ctrl-C
		} else {
			_ = cmd.Process.Signal(syscall.SIGINT)
		}
	}
	p.kill = func() { _ = cmd.Process.Kill() }
	go func() {
		<-p.done
		if stdin != nil {
			_ = stdin.Close()
		}
	}()
	return p, nil
}

// Close ends the shared connection.
func (s *SSHRunner) Close() error {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = exec.CommandContext(ctx, s.Binary, "-o", "ControlPath="+s.control, "-O", "exit", s.Dest).Run()
	return os.RemoveAll(filepath.Dir(s.control))
}

// LocalRunner runs commands on this Mac: for tests, where the remote
// daemon runs here in user mode.
type LocalRunner struct{}

func (LocalRunner) Describe() string { return "this Mac (local)" }
func (LocalRunner) Close() error     { return nil }

func (LocalRunner) Start(ctx context.Context, c Cmd) (*Proc, error) {
	cmd := exec.Command("/bin/sh", "-c", "echo "+startMarker+"; "+c.Script)
	// Its own process group: an interrupt reaches what the script started.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if c.Stdin != nil {
		cmd.Stdin = strings.NewReader(string(c.Stdin))
	}
	p := newProc(c)
	if err := supervise(p, cmd); err != nil {
		return nil, err
	}
	p.interrupt = func() { _ = syscall.Kill(-cmd.Process.Pid, syscall.SIGINT) }
	p.kill = func() { _ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	return p, nil
}
