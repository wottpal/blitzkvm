// Package hoststream carries the host link's SSH byte stream over WebRTC.
package hoststream

import (
	"errors"
	"io"
	"net"
	"os"
	"sync"
	"time"

	"github.com/pion/webrtc/v4"
)

// Label is the data channel the firmware connects to the
// computer's SSH server; its messages are the TCP stream's bytes.
const Label = "hostlink-ssh"

// ErrHostUnreachable: the firmware closed the SSH channel before the
// computer said anything, because no SSH server answers on the USB link.
var ErrHostUnreachable = errors.New("the remote computer's SSH server doesn't answer on the USB link")

const (
	chunk     = 16 << 10
	highWater = 1 << 20
	// maxQueue bounds what the computer may send ahead of the
	// reader. SSH's window (2 MiB) keeps it far below.
	maxQueue = 32 << 20
)

// Conn is a net.Conn over a data channel. Incoming messages queue in
// memory, so the SCTP reader (which also carries input) never waits for the
// SSH reader; writes wait while the channel's send buffer is full.
type Conn struct {
	dc *webrtc.DataChannel

	opened    chan struct{}
	closed    chan struct{}
	drained   chan struct{}
	closeOnce sync.Once

	mu            sync.Mutex
	cond          *sync.Cond
	queue         []byte
	gotData       bool
	readDeadline  time.Time
	deadlineTimer *time.Timer
}

// New installs the channel handlers before the first SSH packet arrives.
func New(dc *webrtc.DataChannel) *Conn {
	h := &Conn{dc: dc, opened: make(chan struct{}), closed: make(chan struct{}), drained: make(chan struct{}, 1)}
	h.cond = sync.NewCond(&h.mu)
	var openOnce sync.Once
	dc.OnOpen(func() { openOnce.Do(func() { close(h.opened) }) })
	dc.OnClose(h.markClosed)
	dc.OnError(func(error) { h.markClosed() })
	dc.OnMessage(func(msg webrtc.DataChannelMessage) {
		h.mu.Lock()
		if len(h.queue)+len(msg.Data) > maxQueue {
			h.mu.Unlock()
			_ = h.Close()
			return
		}
		h.queue = append(h.queue, msg.Data...)
		h.gotData = true
		h.mu.Unlock()
		h.cond.Broadcast()
	})
	dc.SetBufferedAmountLowThreshold(highWater / 2)
	dc.OnBufferedAmountLow(func() {
		select {
		case h.drained <- struct{}{}:
		default:
		}
	})
	return h
}

func (h *Conn) Opened() <-chan struct{} { return h.opened }
func (h *Conn) Closed() <-chan struct{} { return h.closed }

func (h *Conn) markClosed() {
	h.closeOnce.Do(func() {
		h.mu.Lock()
		close(h.closed)
		h.cond.Broadcast()
		h.mu.Unlock()
	})
}

func (h *Conn) isClosed() bool {
	select {
	case <-h.closed:
		return true
	default:
		return false
	}
}

func (h *Conn) Read(p []byte) (int, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for len(h.queue) == 0 {
		if h.isClosed() {
			if !h.gotData {
				return 0, ErrHostUnreachable
			}
			return 0, io.EOF
		}
		if !h.readDeadline.IsZero() && !time.Now().Before(h.readDeadline) {
			return 0, os.ErrDeadlineExceeded
		}
		h.cond.Wait()
	}
	n := copy(p, h.queue)
	h.queue = h.queue[n:]
	if len(h.queue) == 0 {
		h.queue = nil // let a large burst's buffer go
	}
	return n, nil
}

func (h *Conn) Write(p []byte) (int, error) {
	written := 0
	for written < len(p) {
		for h.dc.BufferedAmount() > highWater && !h.isClosed() {
			select {
			case <-h.drained:
			case <-h.closed:
				return written, net.ErrClosed
			}
		}
		if h.isClosed() {
			return written, net.ErrClosed
		}
		end := min(len(p), written+chunk)
		if err := h.dc.Send(append([]byte(nil), p[written:end]...)); err != nil {
			return written, err
		}
		written = end
	}
	return written, nil
}

func (h *Conn) Close() error {
	err := h.dc.Close()
	h.markClosed()
	return err
}

func (h *Conn) LocalAddr() net.Addr  { return hostLinkAddr("blitzkvm") }
func (h *Conn) RemoteAddr() net.Addr { return hostLinkAddr("computer") }

func (h *Conn) SetDeadline(t time.Time) error { return h.SetReadDeadline(t) }

// SetReadDeadline wakes a waiting Read when t passes. Writes have no
// deadline: they only wait for the channel's buffer to drain.
func (h *Conn) SetReadDeadline(t time.Time) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.readDeadline = t
	if h.deadlineTimer != nil {
		h.deadlineTimer.Stop()
		h.deadlineTimer = nil
	}
	if !t.IsZero() {
		h.deadlineTimer = time.AfterFunc(time.Until(t), func() {
			h.mu.Lock()
			h.cond.Broadcast()
			h.mu.Unlock()
		})
	}
	return nil
}

func (h *Conn) SetWriteDeadline(time.Time) error { return nil }

type hostLinkAddr string

func (a hostLinkAddr) Network() string { return Label }
func (a hostLinkAddr) String() string  { return string(a) }

var _ net.Conn = (*Conn)(nil)
