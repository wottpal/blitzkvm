package rig

import (
	"bytes"
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// Invite is what an owner's pairing code carries (ApprovalKit's
// PairingInvite): "blitzkvm-pair:" and the b64 of this JSON.
type Invite struct {
	V      int         `json:"v"`
	Broker wire.Broker `json:"broker"`
	Name   string      `json:"name"`
	Relay  string      `json:"relay,omitempty"`
	Direct string      `json:"direct,omitempty"`
	Token  wire.Bytes  `json:"token"`
	Owner  string      `json:"owner"`
	Seq    uint64      `json:"seq,omitempty"`
}

const inviteScheme = "blitzkvm-pair:"

// ParseInvite finds a pairing code in text (the code alone, or inside
// other text, as the iPhone app takes it).
func ParseInvite(text string) (*Invite, error) {
	i := strings.Index(strings.ToLower(text), inviteScheme)
	if i < 0 {
		return nil, fmt.Errorf("no pairing code (it starts with %q)", inviteScheme)
	}
	rest := strings.TrimLeft(text[i+len(inviteScheme):], "/")
	end := strings.IndexFunc(rest, func(r rune) bool {
		return !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == '-' || r == '_')
	})
	if end >= 0 {
		rest = rest[:end]
	}
	data, err := wire.B64.Strict().DecodeString(rest)
	if err != nil {
		return nil, fmt.Errorf("pairing code: %w", err)
	}
	var inv Invite
	if err := json.Unmarshal(data, &inv); err != nil {
		return nil, fmt.Errorf("pairing code: %w", err)
	}
	switch {
	case inv.V != 1:
		return nil, fmt.Errorf("pairing code version %d", inv.V)
	case inv.Broker.ID != wire.KID(inv.Broker.Key):
		return nil, errors.New("pairing code: the JetKVM's id doesn't match its key")
	case len(inv.Token) == 0 || inv.Owner == "":
		return nil, errors.New("pairing code: no token or owner")
	}
	if _, err := wire.PublicKey(inv.Broker.Seal); err != nil {
		return nil, fmt.Errorf("pairing code: seal key: %w", err)
	}
	return &inv, nil
}

// String is the invite as a pairing code.
func (inv *Invite) String() string {
	data, _ := json.Marshal(inv)
	return inviteScheme + wire.B64.EncodeToString(data)
}

//go:embed qr.swift
var qrSwift []byte

// ReadQR reads the pairing code from a picture of the QR code (a
// screenshot of the Mac app's pairing sheet, which shows no text), with
// macOS's own detector. It needs Xcode's swift.
func ReadQR(ctx context.Context, image string) (string, error) {
	dir, err := os.MkdirTemp("", "approvals-rig-qr")
	if err != nil {
		return "", err
	}
	defer os.RemoveAll(dir)
	script := filepath.Join(dir, "qr.swift")
	if err := os.WriteFile(script, qrSwift, 0o600); err != nil {
		return "", err
	}
	var out, errOut bytes.Buffer
	cmd := exec.CommandContext(ctx, "/usr/bin/swift", script, image)
	cmd.Stdout, cmd.Stderr = &out, &errOut
	if err := cmd.Run(); err != nil {
		return "", fmt.Errorf("reading the QR code: %v: %s", err, strings.TrimSpace(errOut.String()))
	}
	return strings.TrimSpace(out.String()), nil
}

// enrollBox is the rig's enrollment for the invite, sealed to the broker.
func enrollBox(id *Identity, inv *Invite) ([]byte, error) {
	me := id.Approver()
	env, err := wire.Sign(id.presence, "enroll", wire.Enroll{V: 1, Pairing: wire.PairingHash(inv.Token), Approver: me,
		MAC: wire.EnrollMAC(inv.Token, me)})
	if err != nil {
		return nil, err
	}
	msg, err := json.Marshal(map[string]any{"op": "enroll", "enroll": env})
	if err != nil {
		return nil, err
	}
	return wire.SealBox(inv.Broker.Seal, msg)
}

// sendEnrollment hands the enrollment to the broker: over the JetKVM's own
// WebSocket when its address is known, else through the relay.
func sendEnrollment(ctx context.Context, id *Identity, inv *Invite) (via string, err error) {
	box, err := enrollBox(id, inv)
	if err != nil {
		return "", err
	}
	var directErr error
	if id.Direct != "" {
		if directErr = enrollDirect(ctx, id, box); directErr == nil {
			return "direct", nil
		}
	}
	if id.Relay == "" {
		if directErr != nil {
			return "", fmt.Errorf("the JetKVM at %s didn't take the enrollment (%v), and the pairing code names no relay", id.Direct, directErr)
		}
		return "", errors.New("the pairing code names neither the JetKVM's address nor a relay: pass --device")
	}
	body, _ := json.Marshal(map[string]any{"box": wire.Bytes(box), "pairing": wire.Bytes(wire.PairingHash(inv.Token))})
	url := strings.TrimRight(id.Relay, "/") + "/v1/b/" + id.Broker.ID + "/enroll"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(body))
	if err != nil {
		return "", err
	}
	req.Header.Set("content-type", "application/json")
	resp, err := (&http.Client{Timeout: 15 * time.Second}).Do(req)
	if err != nil {
		return "", fmt.Errorf("relay enroll: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		return "", fmt.Errorf("relay enroll: %s", resp.Status)
	}
	return "relay", nil
}

// enrollDirect sends the one box a device that isn't an approver yet may
// send on the JetKVM's approver WebSocket.
func enrollDirect(ctx context.Context, id *Identity, box []byte) error {
	url, err := directURL(id.Direct)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	c, _, err := dialer.DialContext(ctx, url, nil)
	if err != nil {
		return err
	}
	defer c.Close()
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	var hello struct {
		Op     string `json:"op"`
		Broker string `json:"broker"`
	}
	if err := c.ReadJSON(&hello); err != nil {
		return err
	}
	if hello.Op != "hello" || hello.Broker != id.Broker.ID {
		return fmt.Errorf("another device answers at %s (broker %q, the code names %s)", id.Direct, hello.Broker, id.Broker.ID)
	}
	if err := c.WriteJSON(map[string]any{"op": "box", "box": wire.Bytes(box)}); err != nil {
		return err
	}
	// The broker closes once it has read the box: wait for that, so the box
	// isn't lost with a socket closed under it.
	_ = c.SetReadDeadline(time.Now().Add(3 * time.Second))
	_, _, _ = c.ReadMessage()
	return nil
}
