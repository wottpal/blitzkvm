// approvals-rig tests BlitzKVM's remote approvals end to end on real
// hardware: an approver of its own that triggers harmless requests on the
// remote Mac over SSH, answers them and records everything (README.md).
// Opt-in: it takes over the remote Mac's screen for a while.
package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/spf13/cobra"

	"github.com/wottpal/blitzkvm/tools/approvals-rig/rig"
)

func say(format string, args ...any) { fmt.Printf(format+"\n", args...) }

func main() {
	var dir string
	root := &cobra.Command{
		Use:           "approvals-rig",
		Short:         "End-to-end tests of BlitzKVM's remote approvals against a real JetKVM and remote Mac",
		SilenceUsage:  true,
		SilenceErrors: true,
		PersistentPreRunE: func(*cobra.Command, []string) error {
			if dir != "" {
				return nil
			}
			var err error
			dir, err = rig.DefaultDir()
			return err
		},
	}
	root.PersistentFlags().StringVar(&dir, "dir", "", "Where the test rig's keys live (default ~/Library/Application Support/BlitzKVM/TestRig)")

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	var enroll rig.EnrollOptions
	var pairingImage string
	enrollCmd := &cobra.Command{
		Use:   "enroll",
		Short: "Make the test rig's keys and join a JetKVM with an owner's pairing code",
		RunE: func(*cobra.Command, []string) error {
			switch {
			case pairingImage != "" && enroll.Pairing != "":
				return errors.New("pass --pairing or --pairing-image, not both")
			case pairingImage != "":
				text, err := rig.ReadQR(ctx, pairingImage)
				if err != nil {
					return err
				}
				enroll.Pairing = text
			case enroll.Pairing == "-":
				line, _ := bufio.NewReader(os.Stdin).ReadString('\n')
				enroll.Pairing = line
			case enroll.Pairing == "":
				return errors.New("pass the owner's pairing code: --pairing 'blitzkvm-pair:…', or --pairing-image with a screenshot of the QR code")
			}
			enroll.Dir, enroll.Logf = dir, say
			id, err := rig.Enroll(ctx, enroll)
			if err != nil {
				return err
			}
			say("")
			say("Enrolled as %q (ID %s). It is not an owner.", id.Name, rig.Grouped(id.ID()))
			say("Next: approvals-rig run --ssh user@host --all")
			say("Afterwards: approvals-rig leave, and Revoke the approver in BlitzKVM › Settings › Approvals.")
			return nil
		},
	}
	enrollCmd.Flags().StringVar(&enroll.Pairing, "pairing", "", "The pairing code the Mac app's QR code holds (blitzkvm-pair:…); - reads it from standard input")
	enrollCmd.Flags().StringVar(&pairingImage, "pairing-image", "", "A screenshot of the pairing sheet's QR code (the sheet shows no text)")
	enrollCmd.Flags().StringVar(&enroll.Name, "name", rig.DefaultName, "The approver's name in the roster")
	enrollCmd.Flags().StringVar(&enroll.Device, "device", "", "The JetKVM's address (http://192.168.1.40), when the code names none or another")
	enrollCmd.Flags().StringVar(&enroll.Relay, "relay", "", "The relay's URL, when the code names none or another")
	enrollCmd.Flags().DurationVar(&enroll.Timeout, "timeout", 5*time.Minute, "How long to wait for the owner to add the test rig")

	var device, relay string
	load := func() (*rig.Identity, error) {
		id, err := rig.LoadIdentity(dir)
		if err != nil {
			return nil, err
		}
		if device != "" {
			if !strings.Contains(device, "://") {
				device = "http://" + device
			}
			id.Direct = device
		}
		if relay != "" {
			id.Relay = relay
		}
		return id, nil
	}

	statusCmd := &cobra.Command{
		Use:   "status",
		Short: "Say whether the test rig is enrolled, where, and whether its channels are up",
		RunE: func(*cobra.Command, []string) error {
			id, err := load()
			if errors.Is(err, rig.ErrNotEnrolled) {
				say("Not enrolled: there are no keys in %s.", rig.IdentityPath(dir))
				os.Exit(1)
			}
			if err != nil {
				return err
			}
			info := rig.CheckStatus(ctx, id, dir, 8*time.Second)
			say("Test approver: %q, ID %s", info.Name, rig.Grouped(info.ID))
			say("Keys:          %s (made %s)", info.Path, info.Created.Format("2006-01-02 15:04"))
			say("JetKVM:        broker %s%s", rig.Grouped(info.Broker.ID), orNone(" at ", info.Direct))
			if info.Relay != "" {
				say("Relay:         %s", info.Relay)
			}
			switch {
			case info.Seq == 0:
				say("Roster:        none yet: no owner has added the test rig")
			case !info.Admitted:
				say("Roster:        %d, which no longer lists the test rig: run `approvals-rig leave`", info.Seq)
			case info.Owner:
				say("Roster:        %d, and the test rig is an OWNER there: Revoke it and add it again with \"Also an owner\" unticked", info.Seq)
			default:
				say("Roster:        %d, the test rig is an approver (not an owner)", info.Seq)
			}
			for _, t := range info.Targets {
				say("Remote computer: %s, ID %s", t.Name, rig.Grouped(t.ID))
			}
			up := false
			for _, route := range []rig.Route{rig.RouteDirect, rig.RouteRelay} {
				if state, ok := info.Routes[route]; ok {
					say("Channel %-7s %s", string(route)+":", state)
					up = up || state == "up"
				}
			}
			if info.Admitted {
				say("")
				say("%s", rig.KeyWarning)
			}
			if !up || !info.Admitted {
				os.Exit(1)
			}
			return nil
		},
	}

	var (
		ssh, scenarios, out string
		all, pause          bool
		cfg                 = rig.Config{Timing: rig.DefaultTiming(), Commands: rig.Commands{RemoteBin: rig.DefaultRemoteBin, OpSubcommand: "vault list"}}
	)
	runCmd := &cobra.Command{
		Use:   "run",
		Short: "Run scenarios against the remote Mac and write a report",
		RunE: func(*cobra.Command, []string) error {
			switch {
			case ssh == "":
				return errors.New("name the remote Mac: --ssh user@host")
			case all && scenarios != "":
				return errors.New("pass --scenarios or --all, not both")
			case all:
				cfg.Scenarios = rig.ScenarioIDs()
			case scenarios != "":
				for _, s := range strings.Split(scenarios, ",") {
					if s = strings.TrimSpace(s); s != "" {
						cfg.Scenarios = append(cfg.Scenarios, s)
					}
				}
			default:
				return errors.New("name scenarios with --scenarios a,b,c (see `approvals-rig scenarios`), or pass --all")
			}
			if !rig.ValidOpSubcommand(cfg.Commands.OpSubcommand) {
				return errors.New("--op-subcommand is \"whoami\" or \"vault list\": the rig reads no item")
			}
			if out == "" {
				var err error
				if out, err = rig.DefaultOut(time.Now()); err != nil {
					return err
				}
			}
			if out, _ = filepath.Abs(out); rig.InsideRepository(out) {
				return fmt.Errorf("--out %s is inside a git repository: reports hold addresses and pictures of the screen", out)
			}
			id, err := load()
			if err != nil {
				return err
			}
			if id.DecodedRoster() == nil {
				return errors.New("the test rig isn't added yet: run `approvals-rig enroll` again")
			}
			approver := rig.NewApprover(id, dir)
			// The channels outlive an interrupt: what the run changed is
			// put back over them and over SSH.
			channels, closeChannels := context.WithCancel(context.Background())
			defer closeChannels()
			if err := approver.Start(channels); err != nil {
				return err
			}
			if !approver.WaitUp(ctx, 15*time.Second) {
				return fmt.Errorf("no channel to the JetKVM came up (direct: %s; relay: %s): see `approvals-rig status`",
					orNone("", approver.LastError(rig.RouteDirect)), orNone("", approver.LastError(rig.RouteRelay)))
			}
			// The roster that follows the login.
			time.Sleep(500 * time.Millisecond)
			switch _, admitted, owner := approver.Roster(); {
			case !admitted:
				return errors.New("the roster no longer lists the test rig: run `approvals-rig leave`, then enroll again")
			case owner:
				return rig.ErrOwner
			}
			runner, err := rig.NewSSHRunner(ssh)
			if err != nil {
				return err
			}
			defer runner.Close()
			if pause {
				cfg.Between = func(i int) {
					say("")
					say("Run %d of %d: change the remote display's resolution now, then press Return.", i, cfg.Repeat)
					_, _ = bufio.NewReader(os.Stdin).ReadString('\n')
				}
			}
			cfg.Logf = say
			say("Test approver %q on %s, commands over ssh %s.", id.Name, strings.Join(routes(approver), " and "), ssh)
			say("%s", rig.KeyWarning)
			say("Screen scenarios show prompts on the remote Mac's screen and let the JetKVM click and type there. Ctrl-C stops the run and puts things back.")
			say("")
			report, err := rig.Run(ctx, cfg, approver, runner)
			if err != nil {
				return err
			}
			if err := report.Write(out); err != nil {
				return err
			}
			say("")
			say("%d passed, %d failed, %d skipped.", report.Summary.Passed, report.Summary.Failed, report.Summary.Skipped)
			for _, w := range report.Warnings {
				say("Note: %s", w)
			}
			say("Report: %s", filepath.Join(out, "index.html"))
			if code := report.ExitCode(); code != 0 {
				closeChannels()
				_ = runner.Close()
				os.Exit(code)
			}
			return nil
		},
	}
	runCmd.Flags().StringVar(&ssh, "ssh", "", "The remote Mac, as ssh takes it: user@host")
	runCmd.Flags().StringVar(&scenarios, "scenarios", "", "Scenarios to run, comma-separated, in this order (lock-screen always goes last)")
	runCmd.Flags().BoolVar(&all, "all", false, "Run every scenario")
	runCmd.Flags().StringVar(&out, "out", "", "Where the report goes (default a new folder in ~/Backups/blitzkvm/approvals-rig; never inside a repository)")
	runCmd.Flags().IntVar(&cfg.Repeat, "repeat", 1, "Run the scenarios this many times (a wrong password is used once per kind all the same)")
	runCmd.Flags().BoolVar(&pause, "pause-between", false, "With --repeat: wait for Return before each further run, to change the remote display's resolution meanwhile")
	runCmd.Flags().BoolVar(&cfg.CollectLogs, "collect-logs", false, "Read the remote daemon's logs for the run's time (sudo over SSH, approved by the test rig itself)")
	runCmd.Flags().StringVar(&cfg.Commands.RemoteBin, "remote-bin", rig.DefaultRemoteBin, "blitzkvm-remote on the remote Mac")
	runCmd.Flags().StringVar(&cfg.Commands.Op, "op", "", "The 1Password CLI on the remote Mac (default: found there)")
	runCmd.Flags().StringVar(&cfg.Commands.OpSubcommand, "op-subcommand", "vault list", "What triggers 1Password: \"vault list\" or \"whoami\" (whoami reports a session only and never prompts) (its output is discarded there)")
	runCmd.Flags().StringVar(&cfg.Target, "target", "", "The remote computer's ID for the lock screen, when the roster lists several")
	runCmd.Flags().IntVar(&cfg.AsksPerMinute, "asks-per-minute", 5, "The most requests the rig raises a minute (the remote side allows a user 8)")

	for _, c := range []*cobra.Command{statusCmd, runCmd} {
		c.Flags().StringVar(&device, "device", "", "The JetKVM's address, when it differs from the enrolled one (http://192.168.1.40)")
		c.Flags().StringVar(&relay, "relay", "", "The relay's URL, when it differs from the roster's")
	}

	leaveCmd := &cobra.Command{
		Use:   "leave",
		Short: "Delete the test rig's keys and say how to revoke its approver",
		RunE: func(*cobra.Command, []string) error {
			id, loadErr := rig.LoadIdentity(dir)
			removed, err := rig.RemoveIdentity(dir)
			if err != nil {
				return err
			}
			if !removed {
				say("There were no keys in %s.", rig.IdentityPath(dir))
				return nil
			}
			say("Deleted the test rig's keys (%s): nothing can approve with them any more.", rig.IdentityPath(dir))
			if loadErr == nil {
				say("The JetKVM's roster still lists the approver %q (ID %s).", id.Name, rig.Grouped(id.ID()))
			} else {
				say("The JetKVM's roster still lists the test rig's approver.")
			}
			say("Revoke it now: BlitzKVM › Settings › Approvals, the JetKVM's approvers, Revoke next to the test rig (Touch ID).")
			return nil
		},
	}

	listCmd := &cobra.Command{
		Use:   "scenarios",
		Short: "List the scenarios",
		Run: func(*cobra.Command, []string) {
			for _, s := range rig.Scenarios() {
				screen := ""
				if s.Screen {
					screen = " [screen]"
				}
				say("%-16s %s%s\n                 %s", s.ID, s.Title, screen, s.About)
			}
		},
	}

	root.AddCommand(enrollCmd, statusCmd, runCmd, leaveCmd, listCmd)
	if err := root.ExecuteContext(ctx); err != nil {
		fmt.Fprintln(os.Stderr, "approvals-rig:", err)
		os.Exit(1)
	}
}

func orNone(prefix, s string) string {
	if s == "" {
		if prefix == "" {
			return "not tried"
		}
		return ""
	}
	return prefix + s
}

func routes(a *rig.Approver) []string {
	var up []string
	for _, r := range []rig.Route{rig.RouteDirect, rig.RouteRelay} {
		if a.Up()[r] {
			up = append(up, "the "+string(r)+" channel")
		}
	}
	return up
}
