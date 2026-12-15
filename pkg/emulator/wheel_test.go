package emulator

import (
	"context"
	"slices"
	"testing"
	"time"

	"github.com/wottpal/blitzkvm/pkg/client"
	"github.com/wottpal/blitzkvm/pkg/video/openh264"
)

func TestVersionAtLeast(t *testing.T) {
	for _, c := range []struct {
		version string
		want    bool
	}{
		{"0.5.11", true}, {"0.5.12", true}, {"0.6.0", true}, {"1.0.0", true}, {"v0.5.11", true},
		{"0.5.11-dev202611191401", true}, {"0.5.10", false}, {"0.5.9", false}, {"0.4.99", false},
		{"", false}, {"0.5", false}, {"x.5.11", false},
	} {
		if got := client.VersionAtLeast(c.version, 0, 5, 11); got != c.want {
			t.Errorf("VersionAtLeast(%q) = %v, want %v", c.version, got, c.want)
		}
	}
}

// JetKVM's own firmware 0.5.11 has no wheelReport method: wheel reports go
// over HID-RPC (jetkvm/kvm#1462), also without the fork's getFirmwareFeatures.
// Before 0.5.11 they go over JSON-RPC (TestClientConnectsAndRPCWorks).
func TestWheelOverHIDRPCOnStock0511(t *testing.T) {
	srv, err := NewServer(Config{ListenAddr: "127.0.0.1:0", ICELoopbackOnly: true, AuthMode: AuthModeNoPassword,
		DeviceVersion: "0.5.11"})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	errCh := make(chan error, 1)
	go func() { errCh <- srv.ListenAndServe(ctx) }()
	t.Cleanup(func() {
		cancel()
		select {
		case <-errCh:
		case <-time.After(2 * time.Second):
			t.Error("server did not shut down")
		}
	})
	deadline := time.Now().Add(2 * time.Second)
	for srv.BaseURL() == "" && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	c, err := client.New(client.Config{BaseURL: srv.BaseURL(), ICELoopbackOnly: true, RPCTimeout: 2 * time.Second,
		NewVideoSink: openh264.NewSink})
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if err := c.Connect(ctx); err != nil {
		t.Fatal(err)
	}
	waitCtx, waitCancel := context.WithTimeout(ctx, 5*time.Second)
	defer waitCancel()
	if err := c.WaitForHID(waitCtx); err != nil {
		t.Fatal(err)
	}
	// The probe has run once it says the stock firmware lists nothing.
	if c.HasFirmwareFeature(waitCtx, client.FeatureHIDRPCWheel) {
		t.Fatal("stock firmware lists no features")
	}
	// A short drag, a reversal and horizontal motion. The button change
	// goes through the same ordered HID channel and marks the end.
	for _, step := range [][2]int8{{1, 0}, {1, 0}, {-1, 0}, {0, -1}} {
		if err := c.SendWheel(step[0], step[1]); err != nil {
			t.Fatal(err)
		}
	}
	if err := c.SendAbsPointer(16000, 8000, 1); err != nil {
		t.Fatal(err)
	}
	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		var got []string
		for _, in := range srv.Inputs() {
			switch in.Type {
			case "hidrpc.Wheel":
				got = append(got, in.Data)
			case "hidrpc.Pointer":
				want := []string{"{Y:1 X:0}", "{Y:1 X:0}", "{Y:-1 X:0}", "{Y:0 X:-1}"}
				if !slices.Equal(got, want) {
					t.Fatalf("wheel reports before pointer: got %v, want %v", got, want)
				}
				return
			case "rpc.wheelReport":
				t.Fatalf("wheel went over JSON-RPC, which 0.5.11 no longer has: %+v", in)
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("no pointer after wheel reports; inputs: %+v", srv.Inputs())
}
