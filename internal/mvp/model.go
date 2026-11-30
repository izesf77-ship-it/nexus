// Package mvp implements the Stage 4 backend MVP: accounts, devices, chats,
// messages, attachments and sessions on top of the Stage 2/3 delivery engine.
package mvp

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base32"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"golang.org/x/crypto/argon2"
)

var (
	ErrInvalid      = errors.New("invalid request")
	ErrUnauthorized = errors.New("unauthorized")
	ErrForbidden    = errors.New("forbidden")
	ErrNotFound     = errors.New("not found")
	ErrConflict     = errors.New("conflict")
	ErrUnavailable  = errors.New("unavailable")
)

var base32NoPad = base32.StdEncoding.WithPadding(base32.NoPadding)

// newULID returns a 26-character Crockford base32 identifier compatible with
// the database CHECK constraints.
func newULID() string {
	const alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
	var raw [16]byte
	ms := uint64(time.Now().UnixMilli())
	raw[0] = byte(ms >> 40)
	raw[1] = byte(ms >> 32)
	raw[2] = byte(ms >> 24)
	raw[3] = byte(ms >> 16)
	raw[4] = byte(ms >> 8)
	raw[5] = byte(ms)
	_, _ = rand.Read(raw[6:])
	out := make([]byte, 26)
	ts := ms
	for i := 9; i >= 0; i-- {
		out[i] = alphabet[ts&31]
		ts >>= 5
	}
	hi := uint64(0)
	for i := 0; i < 8; i++ {
		hi = hi<<8 | uint64(raw[6+i])
	}
	lo := uint64(raw[14])<<8 | uint64(raw[15])
	for i := 25; i >= 10; i-- {
		out[i] = alphabet[lo&31]
		lo = (lo >> 5) | (hi&31)<<11
		hi >>= 5
	}
	return string(out)
}

func hashToken(token string) []byte {
	sum := sha256.Sum256([]byte(token))
	return sum[:]
}

func randomBytes(n int) []byte {
	buf := make([]byte, n)
	if _, err := rand.Read(buf); err != nil {
		panic(fmt.Sprintf("crypto/rand: %v", err))
	}
	return buf
}

func randomCode() string {
	return base32NoPad.EncodeToString(randomBytes(20))
}

func argonHash(secret string, salt []byte) []byte {
	return argon2.IDKey([]byte(secret), salt, 1, 64*1024, 4, 32)
}

func constantTimeEqual(a, b []byte) bool {
	return subtle.ConstantTimeCompare(a, b) == 1
}

// decodePubkey accepts raw std base64 or URL base64, 32 bytes.
func decodePubkey(s string) ([]byte, error) {
	for _, enc := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.RawURLEncoding} {
		if b, err := enc.DecodeString(s); err == nil {
			if len(b) != ed25519.PublicKeySize {
				return nil, fmt.Errorf("%w: public key must be 32 bytes", ErrInvalid)
			}
			return b, nil
		}
	}
	return nil, fmt.Errorf("%w: bad base64", ErrInvalid)
}

func decodeSig(s string) ([]byte, error) {
	for _, enc := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.RawURLEncoding} {
		if b, err := enc.DecodeString(s); err == nil && len(b) == ed25519.SignatureSize {
			return b, nil
		}
	}
	return nil, fmt.Errorf("%w: bad signature encoding", ErrInvalid)
}

// DeviceCertMessage is the canonical byte string signed by the account key.
func DeviceCertMessage(accountID, deviceID, publicKeyB64, issuedAt string) []byte {
	return []byte(strings.Join([]string{"nexus-device-v1", accountID, deviceID, publicKeyB64, issuedAt}, "|"))
}

type ErrorBody struct {
	Type      string `json:"type"`
	Title     string `json:"title"`
	Status    int    `json:"status"`
	Code      string `json:"code"`
	Detail    string `json:"detail,omitempty"`
	RequestID string `json:"request_id,omitempty"`
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, status int, code, detail string) {
	writeJSON(w, status, ErrorBody{
		Type:   "https://docs.nexus.chat/errors/" + code,
		Title:  http.StatusText(status),
		Status: status,
		Code:   code,
		Detail: detail,
	})
}

func isNoRows(err error) bool { return errors.Is(err, pgx.ErrNoRows) }
