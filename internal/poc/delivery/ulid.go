package delivery

import (
	"crypto/rand"
	"encoding/binary"
	"time"
)

// Crockford base32, as required by the ULID id format used across NEXUS
// (see DATABASE.md: ids are 26-character ULIDs).
const crockford = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

// NewULID returns a lexicographically sortable 26-character id.
func NewULID() string {
	return NewULIDAt(time.Now())
}

// NewULIDAt is NewULID with an explicit timestamp; used by tests.
func NewULIDAt(t time.Time) string {
	var raw [16]byte
	ms := uint64(t.UnixMilli())
	raw[0] = byte(ms >> 40)
	raw[1] = byte(ms >> 32)
	raw[2] = byte(ms >> 24)
	raw[3] = byte(ms >> 16)
	raw[4] = byte(ms >> 8)
	raw[5] = byte(ms)
	if _, err := rand.Read(raw[6:]); err != nil {
		panic("crypto/rand failed: " + err.Error())
	}
	return encodeULID(raw)
}

func encodeULID(raw [16]byte) string {
	var out [26]byte
	// 48-bit timestamp => 10 characters.
	ts := uint64(raw[0])<<40 | uint64(raw[1])<<32 | uint64(raw[2])<<24 |
		uint64(raw[3])<<16 | uint64(raw[4])<<8 | uint64(raw[5])
	for i := 9; i >= 0; i-- {
		out[i] = crockford[ts&0x1F]
		ts >>= 5
	}
	// 80 bits of randomness => 16 characters.
	var rnd [10]byte
	copy(rnd[:], raw[6:])
	hi := binary.BigEndian.Uint64(rnd[0:8])
	lo := binary.BigEndian.Uint16(rnd[8:10])
	for i := 25; i >= 10; i-- {
		out[i] = crockford[lo&0x1F]
		lo = (lo >> 5) | uint16(hi&0x1F)<<11
		hi >>= 5
	}
	return string(out[:])
}

// ValidULID reports whether s matches the format enforced by the database
// CHECK constraints in migrations/0001_init.up.sql.
func ValidULID(s string) bool {
	if len(s) != 26 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		ok := (c >= '0' && c <= '9') || (c >= 'A' && c <= 'H') ||
			(c >= 'J' && c <= 'K') || (c >= 'M' && c <= 'N') ||
			(c >= 'P' && c <= 'T') || (c >= 'V' && c <= 'Z')
		if !ok {
			return false
		}
	}
	return true
}
