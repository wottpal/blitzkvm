// Package rig is the approvals test rig: an approver of its own (software
// keys in a file) that triggers harmless requests on the remote Mac over
// SSH, answers them, and records what happened (tools/approvals-rig/README.md).
package rig

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// DefaultName is the approver's name in the roster.
const DefaultName = "BlitzKVM test rig"

// identityFile holds the rig's keys: whoever reads it can approve while the
// rig is on the roster, so it is the owner's alone (0600 in a 0700 folder).
const identityFile = "identity.json"

// Identity is the rig as an approver: its keys and the broker it joined.
type Identity struct {
	V       int    `json:"v"`
	Name    string `json:"name"`
	Created int64  `json:"created"`
	// The keys' scalars. Software keys: nothing but this file protects them.
	Presence  wire.Bytes `json:"presence"`
	Transport wire.Bytes `json:"transport"`
	Seal      wire.Bytes `json:"seal"`

	Broker wire.Broker `json:"broker"`
	// BrokerName is the JetKVM's name as the invite gave it.
	BrokerName string `json:"brokerName,omitempty"`
	// Direct is the JetKVM's base URL (http://192.168.1.40), Relay the relay's.
	Direct string `json:"direct,omitempty"`
	Relay  string `json:"relay,omitempty"`
	// Owner invited the rig: its first roster counts only from that owner,
	// and not older than MinSeq (the invite's).
	Owner  string         `json:"owner"`
	MinSeq uint64         `json:"minSeq,omitempty"`
	Roster *wire.Envelope `json:"roster,omitempty"`

	presence, transport *wire.SigningKey
	seal                *wire.SealKey
}

// DefaultDir is where the identity lives.
func DefaultDir() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, "Library", "Application Support", "BlitzKVM", "TestRig"), nil
}

// NewIdentity makes fresh keys for a broker.
func NewIdentity(name string, invite *Invite) (*Identity, error) {
	presence, err := wire.NewSigningKey()
	if err != nil {
		return nil, err
	}
	transport, err := wire.NewSigningKey()
	if err != nil {
		return nil, err
	}
	seal, err := wire.NewSealKey()
	if err != nil {
		return nil, err
	}
	id := &Identity{V: 1, Name: name, Created: time.Now().Unix(), Presence: presence.Scalar(), Transport: transport.Scalar(),
		Seal: seal.Scalar(), Broker: invite.Broker, BrokerName: invite.Name, Direct: invite.Direct, Relay: invite.Relay,
		Owner: invite.Owner, MinSeq: invite.Seq, presence: presence, transport: transport, seal: seal}
	return id, nil
}

// ErrNotEnrolled means there is no identity file.
var ErrNotEnrolled = errors.New("not enrolled: run `approvals-rig enroll` first")

// LoadIdentity reads the identity from dir.
func LoadIdentity(dir string) (*Identity, error) {
	path := filepath.Join(dir, identityFile)
	info, err := os.Stat(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, ErrNotEnrolled
	}
	if err != nil {
		return nil, err
	}
	if info.Mode().Perm()&0o077 != 0 {
		return nil, fmt.Errorf("%s is readable by others (mode %04o): it holds an approver's keys; run `approvals-rig leave` and enroll again", path, info.Mode().Perm())
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var id Identity
	if err := json.Unmarshal(data, &id); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	if id.presence, err = wire.SigningKeyFromScalar(id.Presence); err != nil {
		return nil, fmt.Errorf("%s: presence key: %w", path, err)
	}
	if id.transport, err = wire.SigningKeyFromScalar(id.Transport); err != nil {
		return nil, fmt.Errorf("%s: transport key: %w", path, err)
	}
	if id.seal, err = wire.SealKeyFromScalar(id.Seal); err != nil {
		return nil, fmt.Errorf("%s: seal key: %w", path, err)
	}
	return &id, nil
}

// Save writes the identity to dir, replacing the file atomically.
func (id *Identity) Save(dir string) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	// MkdirAll leaves an existing folder's mode alone.
	if err := os.Chmod(dir, 0o700); err != nil {
		return err
	}
	data, err := json.MarshalIndent(id, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, identityFile+".*") // 0600
	if err != nil {
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		os.Remove(tmp.Name())
		return err
	}
	if err := tmp.Close(); err != nil {
		os.Remove(tmp.Name())
		return err
	}
	return os.Rename(tmp.Name(), filepath.Join(dir, identityFile))
}

// RemoveIdentity deletes the keys; false when there were none.
func RemoveIdentity(dir string) (bool, error) {
	err := os.Remove(filepath.Join(dir, identityFile))
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	return err == nil, err
}

// IdentityPath is the identity's file in dir.
func IdentityPath(dir string) string { return filepath.Join(dir, identityFile) }

// ID is the approver's id: its presence key's kid.
func (id *Identity) ID() string { return id.presence.ID() }

// Approver is the rig as a roster lists it. The platform is "macos": the
// protocol knows two, and the rig gets no pushes.
func (id *Identity) Approver() wire.Approver {
	return wire.Approver{ID: id.ID(), Name: id.Name, Platform: "macos", Presence: id.presence.Public(),
		Transport: id.transport.Public(), Seal: id.seal.Public()}
}

// DecodedRoster is the roster the rig holds (nil before it was admitted).
func (id *Identity) DecodedRoster() *wire.Roster {
	if id.Roster == nil {
		return nil
	}
	var r wire.Roster
	if err := id.Roster.Peek(&r); err != nil {
		return nil
	}
	return &r
}

// Grouped prints an id in groups of four, as the apps show it.
func Grouped(id string) string {
	var parts []string
	for len(id) > 4 {
		parts = append(parts, id[:4])
		id = id[4:]
	}
	return strings.Join(append(parts, id), " ")
}

// acceptRoster takes a roster from the broker under the protocol's rules:
// the first one only from the inviting owner and not older than the
// invite, later ones from an owner of the roster held, with a higher seq.
func (id *Identity) acceptRoster(env *wire.Envelope) (*wire.Roster, error) {
	current := id.DecodedRoster()
	if current == nil && env != nil && env.Key != id.Owner {
		return nil, errors.New("first roster from another owner than the one who invited the rig")
	}
	next, err := wire.AcceptRoster(current, env)
	if err != nil {
		return nil, err
	}
	if current == nil && next.Seq < id.MinSeq {
		return nil, errors.New("first roster is older than the invite")
	}
	if next.Broker.ID != id.Broker.ID || string(next.Broker.Key) != string(id.Broker.Key) ||
		string(next.Broker.Seal) != string(id.Broker.Seal) {
		return nil, wire.ErrRosterBroker
	}
	id.Roster = env
	// The roster says where the relay is, also when it says there is none.
	id.Relay = next.Relay
	return next, nil
}
