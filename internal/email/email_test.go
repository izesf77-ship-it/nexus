package email

import (
	"context"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestFileProviderWritesPrivateMessage(t *testing.T) {
	dir := t.TempDir()
	p, err := NewFile(dir)
	if err != nil {
		t.Fatal(err)
	}
	msg := OTP("anna@example.org", "123456", 10*time.Minute)
	if err := p.Send(context.Background(), msg); err != nil {
		t.Fatal(err)
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 1 {
		t.Fatalf("files: %v %v", entries, err)
	}
	path := filepath.Join(dir, entries[0].Name())
	info, _ := os.Stat(path)
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("mode = %v", info.Mode().Perm())
	}
	raw, _ := os.ReadFile(path)
	body := string(raw)
	if !strings.Contains(body, "123456") {
		t.Fatal("code missing from message")
	}
	if strings.Contains(msg.Subject, "123456") {
		t.Fatal("code leaked into the subject")
	}
	if !strings.Contains(body, "Content-Type: text/plain; charset=utf-8") {
		t.Fatal("text part missing")
	}
}

func TestDisabledIsNotConfigured(t *testing.T) {
	p, err := New(Config{Provider: "disabled"})
	if err != nil {
		t.Fatal(err)
	}
	if StatusOf(p).Configured {
		t.Fatal("disabled provider claims to be configured")
	}
	if err := p.Send(context.Background(), OTP("a@b.com", "000000", time.Minute)); err != ErrNotConfigured {
		t.Fatalf("err = %v", err)
	}
}

func TestSMTPConfigValidation(t *testing.T) {
	if _, err := New(Config{Provider: "smtp", From: "a@b.com"}); err == nil {
		t.Fatal("SMTP without host accepted")
	}
	if _, err := New(Config{Provider: "smtp", SMTPHost: "smtp.example.org", From: "a@b.com", SMTPTLS: "plain"}); err == nil {
		t.Fatal("unknown TLS mode accepted")
	}
	if _, err := New(Config{Provider: "smtp", SMTPHost: "smtp.example.org", From: "a@b.com", SMTPTLS: "none"}); err == nil {
		t.Fatal("plaintext SMTP to a remote host accepted")
	}
	if _, err := New(Config{Provider: "file"}); err == nil {
		t.Fatal("file provider without a directory accepted")
	}
}

func TestMessageRejectsHeaderInjection(t *testing.T) {
	for _, m := range []Message{
		{To: "a@b.com\r\nBcc: x@y.com", Subject: "s", Text: "t"},
		{To: "a@b.com", Subject: "s\r\nBcc: x@y.com", Text: "t"},
		{To: "a@b.com", Subject: "s", Text: ""},
	} {
		if err := validateMessage(m); err == nil {
			t.Fatalf("accepted %+v", m)
		}
	}
}

func TestTemplatesCarryNoSecretsInSubject(t *testing.T) {
	msgs := []Message{
		OTP("a@b.com", "987654", 15*time.Minute),
		ExistingAccount("a@b.com"),
		AddressUnavailable("a@b.com"),
		EmailChangeRequested("a@b.com", "n***@b.com"),
		EmailChangedNotice("a@b.com", "n***@b.com"),
		EmailChangedConfirmed("a@b.com"),
	}
	for _, m := range msgs {
		if strings.Contains(m.Subject, "987654") {
			t.Fatal("code in a subject")
		}
		if m.Text == "" || m.HTML == "" {
			t.Fatalf("%s: empty body", m.Kind)
		}
	}
}

func TestPickAuthUsesAdvertisedMechanism(t *testing.T) {
	// Beget advertises only LOGIN and answers PLAIN with 504. Choosing from
	// the EHLO list is what makes that server usable at all.
	if got := pickAuth("LOGIN", "u", "p", "h"); got == nil {
		t.Fatal("LOGIN not selected")
	} else if _, ok := got.(*loginAuth); !ok {
		t.Fatalf("expected loginAuth, got %T", got)
	}

	if got := pickAuth("PLAIN LOGIN", "u", "p", "h"); got == nil {
		t.Fatal("PLAIN not selected")
	} else if name := reflect.TypeOf(got).String(); name != "*smtp.plainAuth" {
		t.Fatalf("expected plainAuth, got %s", name)
	}

	if got := pickAuth("CRAM-MD5", "u", "p", "h"); got == nil {
		t.Fatal("CRAM-MD5 not selected")
	}

	if got := pickAuth("XOAUTH2", "u", "p", "h"); got != nil {
		t.Fatalf("unsupported mechanism accepted: %T", got)
	}
}

func TestLoginAuthExchangesUsernameThenPassword(t *testing.T) {
	a := &loginAuth{username: "nexus@example.org", password: "s3cret"}

	mech, initial, err := a.Start(nil)
	if err != nil || mech != "LOGIN" || initial != nil {
		t.Fatalf("start = %q, %v, %v", mech, initial, err)
	}
	if got, err := a.Next([]byte("Username:"), true); err != nil || string(got) != "nexus@example.org" {
		t.Fatalf("username step = %q, %v", got, err)
	}
	if got, err := a.Next([]byte("Password:"), true); err != nil || string(got) != "s3cret" {
		t.Fatalf("password step = %q, %v", got, err)
	}
	if got, err := a.Next(nil, false); err != nil || got != nil {
		t.Fatalf("final step = %q, %v", got, err)
	}
	if _, err := a.Next([]byte("OTP:"), true); err == nil {
		t.Fatal("unexpected challenge accepted")
	}
}
