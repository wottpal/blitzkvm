package wire

import (
	"crypto/ecdh"
	"crypto/hpke"
	"crypto/rand"
	"errors"
	"fmt"
)

// The HPKE suite: DHKEM(P-256, HKDF-SHA256), HKDF-SHA256, AES-256-GCM. The
// standard library's, not circl's: the firmware's go.mod replaces circl with
// an old fork of it that its NetBird client needs.
var (
	suiteKDF  = hpke.HKDFSHA256()
	suiteAEAD = hpke.AES256GCM()
)

const (
	infoBox    = "BKA1 box"
	infoSecret = "BKA1 secret"
	encSize    = 65
	tagSize    = 16
)

// BoxOverhead is how much longer a box is than what it seals: the HPKE
// encapsulated key and the AEAD tag.
const BoxOverhead = encSize + tagSize

// SealKey is a P-256 key-agreement key that opens boxes.
type SealKey struct{ Private *ecdh.PrivateKey }

// NewSealKey makes a random key.
func NewSealKey() (*SealKey, error) {
	k, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	return &SealKey{k}, nil
}

// SealKeyFromScalar loads a key from its 32-byte scalar.
func SealKeyFromScalar(d []byte) (*SealKey, error) {
	k, err := ecdh.P256().NewPrivateKey(d)
	if err != nil {
		return nil, err
	}
	return &SealKey{k}, nil
}

// Scalar is the key's 32-byte scalar, for storage.
func (k *SealKey) Scalar() []byte { return k.Private.Bytes() }

// Public is the X9.63 public key.
func (k *SealKey) Public() []byte { return k.Private.PublicKey().Bytes() }

// ID is the public key's kid.
func (k *SealKey) ID() string { return KID(k.Public()) }

func seal(to []byte, info string, aad, plaintext []byte) ([]byte, error) {
	point, err := ecdh.P256().NewPublicKey(to)
	if err != nil {
		return nil, fmt.Errorf("seal key: %w", err)
	}
	pub, err := hpke.NewDHKEMPublicKey(point)
	if err != nil {
		return nil, fmt.Errorf("seal key: %w", err)
	}
	enc, sender, err := hpke.NewSender(pub, suiteKDF, suiteAEAD, []byte(info))
	if err != nil {
		return nil, err
	}
	ct, err := sender.Seal(aad, plaintext)
	if err != nil {
		return nil, err
	}
	return append(enc, ct...), nil
}

// ErrOpen means a box didn't open: another recipient, other aad, tampered.
var ErrOpen = errors.New("box doesn't open")

func (k *SealKey) open(box []byte, info string, aad []byte) ([]byte, error) {
	if len(box) < BoxOverhead {
		return nil, ErrOpen
	}
	priv, err := hpke.NewDHKEMPrivateKey(k.Private)
	if err != nil {
		return nil, err
	}
	recipient, err := hpke.NewRecipient(box[:encSize], priv, suiteKDF, suiteAEAD, []byte(info))
	if err != nil {
		return nil, ErrOpen
	}
	plaintext, err := recipient.Open(aad, box[encSize:])
	if err != nil {
		return nil, ErrOpen
	}
	return plaintext, nil
}

// SealBox seals a message to the seal key to (X9.63).
func SealBox(to, message []byte) ([]byte, error) {
	return seal(to, infoBox, []byte(KID(to)), message)
}

// OpenBox opens a box sealed to k.
func (k *SealKey) OpenBox(box []byte) ([]byte, error) {
	return k.open(box, infoBox, []byte(k.ID()))
}

// SealSecret seals a secret to a request's seal key, bound to the request.
func SealSecret(to []byte, requestDigest [32]byte, secret []byte) ([]byte, error) {
	return seal(to, infoSecret, requestDigest[:], secret)
}

// OpenSecret opens a secret sealed to k for the request.
func (k *SealKey) OpenSecret(box []byte, requestDigest [32]byte) ([]byte, error) {
	return k.open(box, infoSecret, requestDigest[:])
}
