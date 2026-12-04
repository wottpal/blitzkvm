package rig

import (
	"bytes"
	"context"
	"image"
	"image/color"
	"image/jpeg"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// These tests need no emulator and no daemon: they always run.

func testInvite(t *testing.T) *Invite {
	t.Helper()
	key, _ := wire.NewSigningKey()
	seal, _ := wire.NewSealKey()
	owner, _ := wire.NewSigningKey()
	return &Invite{V: 1, Broker: wire.Broker{ID: key.ID(), Key: key.Public(), Seal: seal.Public()}, Name: "Mac mini JetKVM",
		Direct: "http://192.168.1.40", Relay: "https://relay.example", Token: wire.Nonce(32), Owner: owner.ID(), Seq: 7}
}

func TestParseInvite(t *testing.T) {
	inv := testInvite(t)
	code := inv.String()
	for name, text := range map[string]string{"alone": code, "in other text": "scan this: " + code + " (5 minutes)",
		"as a link": strings.Replace(code, "blitzkvm-pair:", "BlitzKVM-Pair://", 1), "with a newline": code + "\n"} {
		got, err := ParseInvite(text)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if got.Broker.ID != inv.Broker.ID || string(got.Token) != string(inv.Token) || got.Owner != inv.Owner || got.Seq != 7 ||
			got.Direct != inv.Direct || got.Relay != inv.Relay {
			t.Errorf("%s: %+v", name, got)
		}
	}
	// A code whose broker id isn't its key's would pair the rig with another JetKVM.
	forged := *inv
	other, _ := wire.NewSigningKey()
	forged.Broker.Key = other.Public()
	for name, text := range map[string]string{"no code": "hello", "not b64": "blitzkvm-pair:***", "not JSON": "blitzkvm-pair:aGVsbG8",
		"another key": forged.String()} {
		if _, err := ParseInvite(text); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestIdentityFile(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "TestRig")
	if _, err := LoadIdentity(dir); err != ErrNotEnrolled {
		t.Fatalf("no identity: %v", err)
	}
	id, err := NewIdentity(DefaultName, testInvite(t))
	if err != nil {
		t.Fatal(err)
	}
	if err := id.Save(dir); err != nil {
		t.Fatal(err)
	}
	info, _ := os.Stat(IdentityPath(dir))
	folder, _ := os.Stat(dir)
	if info.Mode().Perm() != 0o600 || folder.Mode().Perm() != 0o700 {
		t.Fatalf("modes: file %04o, folder %04o", info.Mode().Perm(), folder.Mode().Perm())
	}
	loaded, err := LoadIdentity(dir)
	if err != nil || loaded.ID() != id.ID() || loaded.Approver().Platform != "macos" || len(loaded.ID()) != 24 {
		t.Fatalf("loaded: %v %+v", err, loaded)
	}
	// Keys anyone can read aren't used.
	if err := os.Chmod(IdentityPath(dir), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadIdentity(dir); err == nil || !strings.Contains(err.Error(), "readable by others") {
		t.Fatalf("a world-readable identity: %v", err)
	}
	if removed, err := RemoveIdentity(dir); !removed || err != nil {
		t.Fatal(removed, err)
	}
	if removed, _ := RemoveIdentity(dir); removed {
		t.Fatal("removed twice")
	}
	if got := Grouped("0123456789abcdef01234567"); got != "0123 4567 89ab cdef 0123 4567" {
		t.Error(got)
	}
}

// TestFirstRoster: the rig takes its first roster only from the owner who
// invited it, not older than the invite, and for the invite's JetKVM.
func TestFirstRoster(t *testing.T) {
	broker, _ := wire.NewSigningKey()
	brokerSeal, _ := wire.NewSealKey()
	owner, _ := wire.NewSigningKey()
	other, _ := wire.NewSigningKey()
	inv := &Invite{V: 1, Broker: wire.Broker{ID: broker.ID(), Key: broker.Public(), Seal: brokerSeal.Public()},
		Token: wire.Nonce(32), Owner: owner.ID(), Seq: 5}
	approver := func(k *wire.SigningKey) wire.Approver {
		return wire.Approver{ID: k.ID(), Name: "x", Platform: "macos", Presence: k.Public(), Transport: k.Public(), Seal: brokerSeal.Public()}
	}
	roster := func(signer *wire.SigningKey, seq uint64, b wire.Broker, id *Identity) *wire.Envelope {
		r := wire.Roster{V: 1, Seq: seq, Issued: 1, Broker: b, Owners: []string{owner.ID(), other.ID()},
			Approvers: []wire.Approver{approver(owner), approver(other), id.Approver()}}
		env, _ := wire.Sign(signer, "roster", r)
		return env
	}
	fresh := func() *Identity {
		id, _ := NewIdentity(DefaultName, inv)
		return id
	}
	id := fresh()
	if _, err := id.acceptRoster(roster(other, 6, inv.Broker, id)); err == nil {
		t.Error("took a first roster from another owner")
	}
	if _, err := id.acceptRoster(roster(owner, 4, inv.Broker, id)); err == nil {
		t.Error("took a first roster older than the invite")
	}
	elsewhere, _ := wire.NewSigningKey()
	if _, err := id.acceptRoster(roster(owner, 6, wire.Broker{ID: elsewhere.ID(), Key: elsewhere.Public(), Seal: brokerSeal.Public()}, id)); err == nil {
		t.Error("took a roster for another JetKVM")
	}
	if id.Roster != nil {
		t.Fatal("a refused roster was kept")
	}
	if r, err := id.acceptRoster(roster(owner, 6, inv.Broker, id)); err != nil || r.Seq != 6 {
		t.Fatalf("the inviting owner's roster: %v", err)
	}
	// Later rosters: any owner's, newer only.
	if _, err := id.acceptRoster(roster(other, 6, inv.Broker, id)); err != wire.ErrRosterStale {
		t.Errorf("a roster that isn't newer: %v", err)
	}
	if _, err := id.acceptRoster(roster(other, 7, inv.Broker, id)); err != nil {
		t.Errorf("another owner's newer roster: %v", err)
	}
}

func TestShellQuote(t *testing.T) {
	for _, s := range []string{"plain", "it's", "a b", `"$HOME" $(id) \n`, "", "'''"} {
		out, err := runLocal(t, "printf %s "+shellQuote(s))
		if err != nil || out != s {
			t.Errorf("%q came back as %q (%v)", s, out, err)
		}
	}
}

func runLocal(t *testing.T, script string) (string, error) {
	t.Helper()
	p, err := LocalRunner{}.Start(context.Background(), Cmd{Name: "test", Script: script})
	if err != nil {
		return "", err
	}
	if !p.Wait(context.Background(), 10*time.Second) {
		t.Fatal("a local command didn't end")
	}
	return strings.TrimSuffix(p.Output(), "\n"), nil
}

// fakeSSH stands in for ssh: it runs the remote command on this Mac, as
// the remote login shell would (one string, parsed by a shell).
const fakeSSH = `#!/bin/sh
for a in "$@"; do last=$a; done
case " $* " in *" -O exit "*) exit 0;; esac
exec /bin/sh -c "$last"
`

func fakeSSHRunner(t *testing.T) *SSHRunner {
	t.Helper()
	bin := filepath.Join(t.TempDir(), "ssh")
	if err := os.WriteFile(bin, []byte(fakeSSH), 0o700); err != nil {
		t.Fatal(err)
	}
	r, err := NewSSHRunner("alex@192.168.1.40")
	if err != nil {
		t.Fatal(err)
	}
	r.Binary = bin
	t.Cleanup(func() { r.Close() })
	return r
}

// TestSSHRunner: a script reaches the remote sh whole, whatever it quotes;
// output, exit status, the start marker and stdin work; a command that
// hangs is cut off.
func TestSSHRunner(t *testing.T) {
	r := fakeSSHRunner(t)
	args := strings.Join(r.args(Cmd{Script: "true", PTY: true}), " ")
	for _, want := range []string{"BatchMode=yes", "-tt", "alex@192.168.1.40 -- /bin/sh -c 'echo RIG-START; true'"} {
		if !strings.Contains(args, want) {
			t.Errorf("ssh arguments %q lack %q", args, want)
		}
	}
	if strings.Contains(strings.Join(r.args(Cmd{Script: "true"}), " "), "-tt") {
		t.Error("a command without a terminal got one")
	}
	c := Commands{RemoteBin: "/Library/Application Support/BlitzKVM/Remote/blitzkvm-remote"}
	p, err := r.Start(context.Background(), Cmd{Name: "quoting", Script: `printf '%s\n' ` + shellQuote(c.RemoteBin) + ` "it's $((6*7))"; exit 3`})
	if err != nil {
		t.Fatal(err)
	}
	if !p.Wait(context.Background(), 10*time.Second) {
		t.Fatal("didn't end")
	}
	if exit, _ := p.Exit(); exit != 3 || p.Output() != c.RemoteBin+"\nit's 42\n" {
		t.Errorf("exit %d, output %q", exit, p.Output())
	}
	if p.Started().Before(p.Lines()[0].At.Add(-5 * time.Second)) {
		t.Error("the start marker set no time")
	}
	p, _ = r.Start(context.Background(), Cmd{Name: "stdin", Script: "/bin/cat", Stdin: []byte("#!/bin/sh\necho hi\n")})
	p.Wait(context.Background(), 10*time.Second)
	if p.Output() != "#!/bin/sh\necho hi\n" {
		t.Errorf("stdin came back as %q", p.Output())
	}
	p, _ = r.Start(context.Background(), Cmd{Name: "hang", Script: "echo up; exec sleep 600"})
	if _, ok := p.WaitLine(context.Background(), 10*time.Second, "up"); !ok {
		t.Fatal("no output from the hanging command")
	}
	p.Kill()
	if !p.Wait(context.Background(), 5*time.Second) {
		t.Fatal("a killed command didn't end")
	}
	if _, err := NewSSHRunner("-oProxyCommand=evil"); err == nil {
		t.Error("an option was taken for a host")
	}
}

// TestCommands: the scripts are valid sh, and each names what its Args say.
func TestCommands(t *testing.T) {
	c := Commands{RemoteBin: DefaultRemoteBin, Op: "/opt/homebrew/bin/op", OpSubcommand: "whoami"}
	dir := "/tmp/approvals-rig.x"
	vault := c
	vault.OpSubcommand = "vault list"
	cmds := []Cmd{c.Preflight(), c.Confirm("it's a test", 10), c.Sudo("m"), c.SudoGrant("a", "b"), c.OpTrigger(dir+"/op-1.sh", dir),
		c.StopOp(dir), c.OpRunning(), c.OnePasswordRunning(), c.QuitOnePassword(), c.StartOnePassword(), c.KeepRunningRead(), c.KeepRunningWrite("1"),
		c.KeepRunningWrite("0"), c.KeepRunningWrite("unset"), c.ScreenLocked(), c.WorkDir(), c.PutFile(dir+"/a", nil),
		c.OpenInTerminal(dir + "/a"), c.ReadFile(dir + "/a"), c.KillPidFile(dir + "/a"), c.RemoveFiles(dir, []string{dir + "/a", dir + "/b"}),
		c.CollectLogs("m"), {Name: "dialog script", Script: string(DialogScript(dir, "t"))}, {Name: "lock script", Script: string(LockScript(dir, "t"))},
		{Name: "op script", Script: string(c.OpScript(dir, "t"))}, {Name: "op script (vault list)", Script: string(vault.OpScript(dir, "t"))}}
	for _, cmd := range cmds {
		check, _ := LocalRunner{}.Start(context.Background(), Cmd{Name: "syntax", Script: "/bin/sh -n", Stdin: []byte(cmd.Script)})
		check.Wait(context.Background(), 10*time.Second)
		if exit, _ := check.Exit(); exit != 0 {
			t.Errorf("%s isn't valid sh: %s\n%s", cmd.Name, check.Output(), cmd.Script)
		}
		// Nothing the rig runs removes recursively, or stops a process by name
		// other than the user's own 1Password.
		if regexp.MustCompile(`rm\s+-[a-zA-Z]*[rR]|killall`).MatchString(cmd.Script) {
			t.Errorf("%s: %s", cmd.Name, cmd.Script)
		}
		for _, line := range strings.Split(cmd.Script, "\n") {
			if strings.Contains(line, "pkill") && line != `/usr/bin/pkill -U "$(/usr/bin/id -u)" -x 1Password` {
				t.Errorf("%s stops more than 1Password: %s", cmd.Name, line)
			}
		}
	}
	if got := c.Confirm("it's a test", 10).Script; !strings.Contains(got, `confirm 'it'\''s a test' --timeout 10`) {
		t.Error(got)
	}
	// op runs from the script, its output discarded.
	if !strings.Contains(string(c.OpScript(dir, "t")), `"$dir/op.pid" '/opt/homebrew/bin/op' whoami >/dev/null 2>&1`+"\n") ||
		!strings.Contains(string(vault.OpScript(dir, "t")), "'/opt/homebrew/bin/op' vault list >/dev/null 2>&1\n") || c.OpArgv() != "/opt/homebrew/bin/op whoami" {
		t.Error(string(c.OpScript(dir, "t")))
	}
	// The trigger starts the script over SSH, in the background, detached
	// from the terminal; op started in Terminal raised no 1Password prompt.
	trig := vault.OpTrigger(dir+"/op-1.sh", dir).Script
	if !strings.Contains(trig, "\n/usr/bin/nohup /bin/sh '/tmp/approvals-rig.x/op-1.sh' </dev/null >/dev/null 2>&1 &\n") ||
		strings.Contains(trig, "/opt/homebrew/bin/op") || strings.Contains(trig, "Terminal") || strings.Contains(trig, "/usr/bin/open") {
		t.Errorf("the trigger must only start the script over SSH, in the background: %s", trig)
	}
	// Nothing on the op path scripts an app: over SSH, osascript raises a
	// privacy prompt on the remote Mac that takes the focus.
	for _, s := range []string{trig, string(c.OpScript(dir, "t")), string(vault.OpScript(dir, "t")), c.StopOp(dir).Script, c.OpRunning().Script} {
		if strings.Contains(s, "osascript") || strings.Contains(s, "Terminal") || strings.Contains(s, `\033]0;`) {
			t.Errorf("the op path must not script Terminal or another app: %s", s)
		}
	}
	if !ValidOpSubcommand("vault list") || ValidOpSubcommand("item get x") || ValidOpSubcommand("read op://x") {
		t.Error("the rig may run more of op than whoami and vault list")
	}
	// The awk program survives two shells and runs both sudos under one awk.
	out, err := runLocal(t, strings.ReplaceAll(c.SudoGrant("a", "b").Script, "/usr/bin/sudo", "echo sudo"))
	want := "sudo -k\nsudo /usr/bin/true a\n" + GrantFirstExit + "0\n" + GrantSecond + "\nsudo -k\nsudo /usr/bin/true b\n" + GrantSecondExit + "0"
	if err != nil || out != want {
		t.Errorf("the grant script printed %q (%v)", out, err)
	}
}

// TestOpScript runs the op script and its trigger on this Mac, unchanged,
// with a stand-in op: the trigger starts the script in the background as
// it does over SSH, nothing opens and no app is scripted. op's pid and
// exit status reach their files and the trigger, op gets its subcommand
// and no terminal, its output stays out, and StopOp ends it through the
// pid file.
func TestOpScript(t *testing.T) {
	dir := t.TempDir()
	stub := func(name, body string) Commands {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte("#!/bin/sh\n"+body), 0o700); err != nil {
			t.Fatal(err)
		}
		return Commands{Op: path, OpSubcommand: "vault list"}
	}
	start := func(c Commands, name string) *Proc {
		t.Helper()
		os.Remove(filepath.Join(dir, opPidFile))
		os.Remove(filepath.Join(dir, opExitFile))
		path := filepath.Join(dir, name+".sh")
		script := string(c.OpScript(dir, "unused"))
		trig := c.OpTrigger(path, dir).Script
		if strings.Contains(script+trig, "osascript") || strings.Contains(script+trig, "Terminal") {
			t.Fatalf("the op path would script an app:\n%s\n%s", trig, script)
		}
		if !strings.Contains(trig, opLaunch(path)) {
			t.Fatalf("the trigger doesn't start the script in the background:\n%s", trig)
		}
		if err := os.WriteFile(path, []byte(script), 0o700); err != nil {
			t.Fatal(err)
		}
		p, err := LocalRunner{}.Start(context.Background(), Cmd{Name: "op trigger", Script: trig})
		if err != nil {
			t.Fatal(err)
		}
		return p
	}
	readPid := func(p *Proc) string {
		t.Helper()
		line, ok := p.WaitLine(context.Background(), 10*time.Second, OpPidLine)
		if !ok {
			t.Fatalf("no pid line: %q", p.Output())
		}
		return strings.TrimPrefix(line.Text, OpPidLine)
	}

	argsFile := filepath.Join(dir, "op.args")
	c := stub("op", `echo "account details"; [ -t 0 ] && tty=tty || tty=none; echo "$$ $* $tty" > `+shellQuote(argsFile)+"; exit 3\n")
	p := start(c, "exits")
	pid := readPid(p)
	if !p.Wait(context.Background(), 10*time.Second) {
		t.Fatalf("the trigger didn't end: %q", p.Output())
	}
	if exit, _ := p.Exit(); exit != 3 || !strings.Contains(p.Output(), OpExitLine+"3\n") {
		t.Errorf("exit %d, output %q", exit, p.Output())
	}
	if strings.Contains(p.Output(), "account details") {
		t.Errorf("op's output reached the rig: %q", p.Output())
	}
	// The pid file names op itself (exec), and op got just its subcommand.
	// Its stdin is /dev/null, not the SSH command's terminal.
	if args, _ := os.ReadFile(argsFile); string(args) != pid+" vault list none\n" {
		t.Errorf("op ran as %q, the pid file says %s", args, pid)
	}

	c = stub("op-hangs", "exec /bin/sleep 30\n")
	p = start(c, "hangs")
	pid = readPid(p)
	if out, err := runLocal(t, c.StopOp(dir).Script); err != nil || out != "" {
		t.Fatalf("StopOp: %q %v", out, err)
	}
	if !p.Wait(context.Background(), 10*time.Second) {
		t.Fatalf("the stopped op didn't end: %q", p.Output())
	}
	if exit, _ := p.Exit(); exit != 143 || !strings.Contains(p.Output(), OpExitLine+"143\n") {
		t.Errorf("exit %d, output %q", exit, p.Output())
	}
	if out, _ := runLocal(t, "kill -0 "+pid+" 2>/dev/null && echo alive"); out == "alive" {
		t.Errorf("op (pid %s) still runs", pid)
	}
	// Once op ended, StopOp signals nothing: its pid may be someone else's.
	stopAgain := strings.Replace(c.StopOp(dir).Script, `kill "$pid"`, `echo would kill "$pid"`, 1)
	if out, _ := runLocal(t, stopAgain); out != "" {
		t.Errorf("StopOp after op's end: %q", out)
	}
}

// TestOpRunningIgnoresTheDaemon: `op daemon`, which op starts itself and
// which outlives it, isn't another op; every other op is, also one whose
// arguments ps can't show.
func TestOpRunningIgnoresTheDaemon(t *testing.T) {
	script := Commands{}.OpRunning().Script
	for old, stand := range map[string]string{"$(/usr/bin/pgrep -x op)": "101 102 103 104 105 106",
		`/bin/ps -o args= -p "$pid"`: `fakeps "$pid"`} {
		if !strings.Contains(script, old) {
			t.Fatalf("the script no longer has %q:\n%s", old, script)
		}
		script = strings.Replace(script, old, stand, 1)
	}
	ps := `fakeps() { case $1 in 101) echo 'op daemon';; 102) echo '/opt/homebrew/bin/op item get *';; 103) echo '/usr/local/bin/op daemon';;
  104) echo '(op)';; 105) return 1;; 106) echo 'op daemon --verbose';; esac; }
`
	out, err := runLocal(t, ps+script)
	want := "102 /opt/homebrew/bin/op item get *\n104 (op)\n106 op daemon --verbose"
	if err != nil || out != want {
		t.Errorf("listed %q (%v), want %q", out, err, want)
	}
}

func TestScenarioList(t *testing.T) {
	ids := ScenarioIDs()
	if ids[len(ids)-1] != lockScreenID {
		t.Errorf("the lock screen isn't last: %v", ids)
	}
	seen := map[string]bool{}
	for _, s := range Scenarios() {
		if seen[s.ID] || s.Title == "" || s.About == "" || (s.Simple == nil) == (s.Run == nil) {
			t.Errorf("scenario %q: twice, or without a title, a description or exactly one way to run", s.ID)
		}
		seen[s.ID] = true
	}
	index := func(id string) int {
		for i, s := range ids {
			if s == id {
				return i
			}
		}
		t.Fatalf("no scenario %s", id)
		return -1
	}
	// What needs 1Password unlocked runs before what quits it.
	if index("op-unlocked") > index("op-not-running") || index("two-at-once") > index("op-not-running") {
		t.Errorf("order: %v", ids)
	}
}

// TestClickPointsMirrorTheRemoteSide: the report draws where the remote
// side would click; the numbers are RemoteCore's, and must stay so.
func TestClickPointsMirrorTheRemoteSide(t *testing.T) {
	dir, _ := os.Getwd()
	var source []byte
	for {
		data, err := os.ReadFile(filepath.Join(dir, "remote", "blitzkvm-remote", "Sources", "RemoteCore", "Facts.swift"))
		if err == nil {
			source = data
			break
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			t.Skip("RemoteCore's Facts.swift isn't here")
		}
		dir = parent
	}
	for _, want := range []string{"buttonInsets: [(x: Double, y: Double)] = [(77, 61), (77, 40)]", "size = (w: 400.0, h: 346.0)",
		"lockedSize = (w: 400.0, h: 402.0)", "[(r.w / 2, 44), (r.w / 2, r.h - 100)]"} {
		if !bytes.Contains(source, []byte(want)) {
			t.Errorf("Facts.swift no longer has %q: update annotate.go's click points to match it", want)
		}
	}
	if buttonInsets[0] != [2]float64{77, 61} || buttonInsets[1] != [2]float64{77, 40} || focusTitleTop != 44 || focusFieldBottom != 100 ||
		lockedPromptHeight != 402 || unlockedPromptHeight != 346 {
		t.Error("annotate.go's click points changed without Facts.swift")
	}
}

func TestMarks(t *testing.T) {
	display := wire.Size{W: 1504, H: 948}
	ask := wire.Ask{Kind: wire.KindOnePassword, Secret: wire.SecretNone,
		Evidence: &wire.Evidence{Window: &wire.Rect{X: 552, Y: 219, W: 400, H: 346}, Display: &display}}
	marks := marksFor(&ask)
	if len(marks) != 3 || marks[1].X != 875 || marks[1].Y != 504 || marks[2].Y != 525 {
		t.Fatalf("marks: %+v", marks)
	}
	ask.Evidence.Window.H = 402
	if locked := marksFor(&ask); len(locked) != 5 || locked[1].X != 752 || locked[1].Y != 219+44 || locked[2].Y != 219+402-100 {
		t.Fatalf("locked marks: %+v", locked)
	}
	if marksFor(&wire.Ask{Kind: wire.KindSecurityAgent, Evidence: &wire.Evidence{Display: &display}}) != nil {
		t.Error("marks without a window")
	}

	// A gray screen of the display's shape, half its size: the marks land
	// where the points are.
	src := image.NewGray(image.Rect(0, 0, 752, 474))
	for i := range src.Pix {
		src.Pix[i] = 128
	}
	var picture bytes.Buffer
	if err := jpeg.Encode(&picture, src, nil); err != nil {
		t.Fatal(err)
	}
	ask.Evidence.Window.H = 346
	marked, err := annotate(picture.Bytes(), display, marksFor(&ask))
	if err != nil {
		t.Fatal(err)
	}
	img, err := jpeg.Decode(bytes.NewReader(marked))
	if err != nil || img.Bounds().Dx() != 1504 || img.Bounds().Dy() != 948 {
		t.Fatalf("marked picture: %v %v", err, img.Bounds())
	}
	colored := func(x, y int) bool {
		r, g, b, _ := color.NRGBAModel.Convert(img.At(x, y)).RGBA()
		return max(r, g, b)-min(r, g, b) > 0x4000
	}
	// The window's left edge, the ring around the first click point (8 px
	// from its center), and plain screen elsewhere.
	if !colored(552, 400) || !colored(875+8, 504) || colored(300, 300) || colored(875+30, 504-60) {
		t.Errorf("marks aren't where the points are: edge %v, ring %v, elsewhere %v %v", colored(552, 400), colored(875+8, 504),
			colored(300, 300), colored(875+30, 504-60))
	}
}

// TestAfter: a screen request is the rig's only when it came, and was
// issued, after the trigger. One from before that a reconnect delivers
// again is someone else's.
func TestAfter(t *testing.T) {
	since := time.Now()
	request := func(first time.Duration, issued int64) *Request {
		return &Request{First: since.Add(first), Ask: wire.Ask{Issued: since.Unix() + issued}}
	}
	if !after(request(200*time.Millisecond, 0), since) || !after(request(time.Second, -2), since) {
		t.Error("a request issued and received after the trigger isn't taken")
	}
	if after(request(200*time.Millisecond, -40), since) {
		t.Error("a request issued before the trigger, received again after it, is taken")
	}
	if after(request(-time.Second, 0), since) {
		t.Error("a request received before the trigger is taken")
	}
}

func TestParseLogs(t *testing.T) {
	from := time.Date(2026, 12, 4, 10, 0, 0, 0, time.UTC)
	text := `BlitzKVM: approved on BlitzKVM test rig
==> /Library/Logs/BlitzKVM/remote.log <==
2026-12-04T09:59:00Z before the run
continued before the run
2026-12-04T10:00:05Z asked sudo
its output
2026-12-04T10:20:00Z after the run

==> /Library/Logs/BlitzKVM/remote-agent.log <==
2026-12-04T10:00:07Z [501] started 1Password
tail: /Library/Logs/BlitzKVM/missing.log: No such file or directory`
	var lines []Line
	for _, l := range strings.Split(text, "\n") {
		lines = append(lines, Line{Text: l})
	}
	files := parseLogs(lines, from, from.Add(10*time.Minute))
	if len(files) != 2 || files[0].Name != "remote.log" || files[0].Lines != 2 || files[0].lines[1].text != "its output" ||
		files[1].Name != "remote-agent.log" || files[1].Lines != 2 {
		t.Fatalf("%+v", files)
	}
}

func TestReportsStayOutOfRepositories(t *testing.T) {
	// A checkout of its own: a folder with .git, and a report two levels in.
	here := filepath.Join(t.TempDir(), "checkout", "tools")
	if err := os.MkdirAll(filepath.Join(filepath.Dir(here), ".git"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(here, 0o700); err != nil {
		t.Fatal(err)
	}
	if !InsideRepository(filepath.Join(here, "out")) {
		t.Fatal("a folder in a checkout doesn't count as inside a repository")
	}
	if err := (&Report{}).Write(filepath.Join(here, "out")); err == nil || !strings.Contains(err.Error(), "inside a git repository") {
		t.Fatalf("a report inside the repository: %v", err)
	}
	if _, err := os.Stat(filepath.Join(here, "out")); err == nil {
		t.Fatal("the folder was made all the same")
	}
	if InsideRepository(t.TempDir()) {
		t.Error("a temporary folder counts as a repository")
	}
	out, err := DefaultOut(time.Now())
	if err != nil || InsideRepository(out) || !strings.Contains(out, filepath.Join("Backups", "blitzkvm", "approvals-rig")) {
		t.Errorf("default report folder %q: %v", out, err)
	}
}

// TestReportPage renders a report with everything in it: text from the
// remote Mac is escaped, and the page loads nothing.
func TestReportPage(t *testing.T) {
	var gray bytes.Buffer
	_ = jpeg.Encode(&gray, image.NewGray(image.Rect(0, 0, 64, 36)), nil)
	ms := int64(1234)
	display := wire.Size{W: 1504, H: 948}
	q := &RequestRecord{Role: "primary", ID: strings.Repeat("ab", 16), Kind: wire.KindOnePassword, Title: `<script>alert("title")</script>`,
		Detail: "Probably requested by: <b>op</b>", Code: "07", Secret: wire.SecretNone, Received: map[Route]time.Time{RouteDirect: time.Now()},
		Evidence: &wire.Evidence{Window: &wire.Rect{X: 1, Y: 2, W: 400, H: 346}, Display: &display},
		Picture: &PictureRecord{File: "01.jpg", Marked: "01-marked.jpg", jpeg: gray.Bytes(), marked: gray.Bytes(),
			Marks: []Mark{{Kind: "click", Label: "Authorize", Color: "#ff375f"}}},
		Statuses: []Status{{State: "failed", Note: `the "note" & <more>`}}, Timings: Timings{Detect: &ms}}
	rep := &Report{Warning: KeyWarning, WrongPassword: WrongPassword, Started: time.Now(), Ended: time.Now(),
		Results: []*Result{{Scenario: "op-unlocked", Title: "1Password", Iteration: 2, Outcome: Failed, Note: "a <note>", Display: &display,
			Checks:   []Check{{Name: "final state", Got: "failed", Want: "done"}},
			Requests: []*RequestRecord{q}, Steps: []StepNote{{Text: "did <this>"}},
			Commands: []*CommandRecord{{Name: "op", Script: "op whoami >/dev/null 2>&1", Output: []Line{{Text: "<out>"}}}}, RemoteLog: []string{"a <log> line"}}},
		Unexpected: []*RequestRecord{{Kind: wire.KindSudo, Title: "sudo <x>"}}, Problems: []string{"a <problem>"}, Warnings: []string{"a <warning>"}}
	page, err := rep.HTML()
	if err != nil {
		t.Fatal(err)
	}
	html := string(page)
	for _, want := range []string{"1234 ms", "1504×948", `class="badge failed"`, "&lt;script&gt;alert", `style="background: #ff375f"`,
		`id="op-unlocked-2"`, "approvals-rig-wrong-password", "data:image/jpeg;base64,", "a &lt;log&gt; line"} {
		if !strings.Contains(html, want) {
			t.Errorf("the page lacks %q", want)
		}
	}
	for _, bad := range []string{"<script>alert", "<b>op</b>", "<more>", "<out>", "<this>", "<problem>", "<warning>", "sudo <x>", "ZgotmplZ",
		`src="http`, `href="http`, "<link", "@import"} {
		if strings.Contains(html, bad) {
			t.Errorf("the page has %q", bad)
		}
	}
}
