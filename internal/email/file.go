package email

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"net/mail"
	"os"
	"path/filepath"
	"time"
)

// File writes messages as .eml files. It exists for local development against
// a viewer, and for the integration test suite. It is not a production
// provider: nothing retries, and the directory is only as protected as the
// host. The README says so.
type File struct {
	dir string
}

func NewFile(dir string) (*File, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, fmt.Errorf("email file dir: %w", err)
	}
	return &File{dir: dir}, nil
}

func (f *File) Name() string { return "file" }

func (f *File) Send(_ context.Context, m Message) error {
	if err := validateMessage(m); err != nil {
		return &DeliveryError{Permanent: true, Code: "invalid_message", Err: err}
	}
	from := &mail.Address{Address: "noreply@nexus.local", Name: "NEXUS"}
	raw, err := renderMessage(from, m)
	if err != nil {
		return &DeliveryError{Permanent: true, Code: "render", Err: err}
	}
	var suffix [6]byte
	_, _ = rand.Read(suffix[:])
	name := fmt.Sprintf("%s-%s.eml", time.Now().UTC().Format("20060102T150405.000000000"), hex.EncodeToString(suffix[:]))
	path := filepath.Join(f.dir, name)
	if err := os.WriteFile(path, raw, 0o600); err != nil {
		return &DeliveryError{Code: "write", Err: err}
	}
	return nil
}
