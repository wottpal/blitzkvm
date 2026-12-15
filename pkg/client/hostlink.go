package client

import (
	"context"
	"errors"
	"net"

	"github.com/wottpal/blitzkvm/pkg/internal/hoststream"
)

// FeatureHostLink: the firmware's USB network link to the computer, and the
// hostlink-ssh data channel to the computer's SSH server (D17).
const FeatureHostLink = "hostLink"

// ErrHostUnreachable: the firmware closed the SSH channel before the
// computer said anything, because no SSH server answers on the USB link.
var ErrHostUnreachable = hoststream.ErrHostUnreachable

// DialHostSSH opens a stream to the computer's SSH server through the
// firmware's host link (FeatureHostLink). The firmware never sees what the
// SSH session carries.
func (c *Client) DialHostSSH(ctx context.Context) (net.Conn, error) {
	c.pcMu.RLock()
	pc := c.pc
	c.pcMu.RUnlock()
	if pc == nil {
		return nil, errors.New("not connected")
	}
	dc, err := pc.CreateDataChannel(hoststream.Label, nil)
	if err != nil {
		return nil, err
	}
	conn := hoststream.New(dc)
	select {
	case <-conn.Opened():
		return conn, nil
	case <-conn.Closed():
		return nil, ErrHostUnreachable
	case <-ctx.Done():
		_ = dc.Close()
		return nil, ctx.Err()
	case <-c.closeCh:
		_ = dc.Close()
		return nil, errors.New("session closed")
	}
}
