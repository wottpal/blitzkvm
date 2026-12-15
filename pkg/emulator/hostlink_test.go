package emulator

import (
	"context"
	"errors"
	"io"
	"net"
	"testing"
	"time"

	"github.com/wottpal/blitzkvm/pkg/client"
)

func TestHostLinkOffClosesSSH(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	srv := startTestServer(t, Config{HostSSH: func(conn net.Conn) {
		_, _ = conn.Write([]byte("x"))
		_, _ = conn.Read(make([]byte, 1))
	}})
	c := connectClient(t, client.Config{BaseURL: srv.BaseURL()})
	set := func(on bool) {
		t.Helper()
		if err := c.Call(ctx, "setHostLinkState", map[string]bool{"enabled": on}, nil); err != nil {
			t.Fatal(err)
		}
	}
	set(true)
	conn, err := c.DialHostSSH(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	deadline, _ := ctx.Deadline()
	_ = conn.SetReadDeadline(deadline)
	var b [1]byte
	if _, err := conn.Read(b[:]); err != nil || b[0] != 'x' {
		t.Fatalf("SSH server greeting: %v, %v", b, err)
	}
	set(false)
	if _, err := conn.Read(b[:]); !errors.Is(err, io.EOF) {
		t.Fatalf("existing channel after disable: %v", err)
	}
	next, err := c.DialHostSSH(ctx)
	if err == nil {
		defer next.Close()
		_ = next.SetReadDeadline(deadline)
		_, err = next.Read(b[:])
	}
	if !errors.Is(err, client.ErrHostUnreachable) {
		t.Fatalf("new channel while disabled: %v", err)
	}
}
