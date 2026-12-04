package identity

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/binary"
	"fmt"
)

// OTP is six decimal digits. Six digits over a ten-minute window, with five
// attempts and a resend cooldown, is the usual trade-off between "a person can
// retype it" and "a script cannot walk the space".
const (
	OTPLength = 6
	// OTPAttempts is how many wrong codes an intent tolerates before it must be
	// restarted. Five leaves a 1-in-200,000 chance per intent, and the resend
	// and per-address limits make buying many intents expensive.
	OTPAttempts = 5
)

// GenerateOTP returns a uniformly random six-digit code. crypto/rand is read as
// a big integer and reduced modulo 10^6; the bias is 2^-42, far below anything
// that matters for a value with a ten-minute life.
func GenerateOTP() (string, error) {
	var buf [8]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return "", fmt.Errorf("otp: %w", err)
	}
	n := binary.BigEndian.Uint64(buf[:]) % 1_000_000
	return fmt.Sprintf("%06d", n), nil
}

// HashOTP binds a code to one intent and to a server-held pepper. A database
// leak alone does not let an attacker test guesses offline: without the pepper
// the digest is useless, and with it each guess still has to be checked against
// a live, attempt-limited intent.
//
// The intent id is in the MAC so the same code in two intents produces two
// different digests and a code cannot be moved between them.
func HashOTP(pepper []byte, intentID, code string) []byte {
	mac := hmac.New(sha256.New, pepper)
	mac.Write([]byte("nexus-otp-v1|"))
	mac.Write([]byte(intentID))
	mac.Write([]byte("|"))
	mac.Write([]byte(code))
	return mac.Sum(nil)
}

// VerifyOTP compares in constant time.
func VerifyOTP(pepper []byte, intentID, code string, want []byte) bool {
	if len(want) != sha256.Size || len(code) != OTPLength {
		return false
	}
	return subtle.ConstantTimeCompare(HashOTP(pepper, intentID, code), want) == 1
}

// ValidOTPShape rejects anything that is not exactly six ASCII digits before a
// hash is computed, so a megabyte of input cannot reach the MAC.
func ValidOTPShape(code string) bool {
	if len(code) != OTPLength {
		return false
	}
	for i := 0; i < len(code); i++ {
		if code[i] < '0' || code[i] > '9' {
			return false
		}
	}
	return true
}
