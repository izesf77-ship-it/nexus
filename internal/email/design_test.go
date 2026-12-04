package email

import (
	"io"
	"mime"
	"mime/multipart"
	"net/mail"
	"strings"
	"testing"
	"time"
)

// The letters are the first thing a new person sees from NEXUS, and they are
// also the only part of the product a mail client can silently break. These
// tests pin the properties that must survive a redesign: the code is present
// and readable, nothing is fetched from the network, and the message is a
// valid multipart/alternative with a plain-text part first.

func TestOTPLetterIsSelfContained(t *testing.T) {
	msg := OTP("anna@example.org", "482915", 15*time.Minute)

	if !strings.Contains(msg.HTML, "482915") {
		t.Fatal("code missing from HTML")
	}
	if !strings.Contains(msg.Text, "482915") {
		t.Fatal("code missing from text")
	}
	if strings.Contains(msg.Subject, "482915") {
		t.Fatal("code leaked into the subject")
	}
	for _, forbidden := range []string{"<img", "<script", "http://", "https://", "@import", "<link"} {
		if strings.Contains(strings.ToLower(msg.HTML), forbidden) {
			t.Fatalf("letter depends on an external or active resource: %q", forbidden)
		}
	}
	if !strings.Contains(msg.HTML, `role="presentation"`) {
		t.Fatal("layout is not table based")
	}
	if !strings.Contains(msg.HTML, "color-scheme") {
		t.Fatal("dark colour scheme is not declared")
	}
}

func TestEveryLetterHasBothBodiesAndNoSecretSubject(t *testing.T) {
	now := time.Now()
	letters := []Message{
		OTP("a@b.com", "987654", 15*time.Minute),
		ResentOTP("a@b.com", "987654", 15*time.Minute),
		Welcome("a@b.com", "anna", now),
		NewDevice("a@b.com", "iPhone 16 Pro", "iOS", "Москва, Россия", now),
		SessionEnded("a@b.com", "iPhone 16 Pro", now),
		SecurityChanged("a@b.com", "Ключ восстановления перевыпущен", now),
		AccountRecovered("a@b.com", "iPhone 16 Pro", "Москва, Россия", now),
		ExistingAccount("a@b.com"),
		AddressUnavailable("a@b.com"),
		EmailChangeRequested("a@b.com", "n***@b.com"),
		EmailChangedNotice("a@b.com", "n***@b.com"),
		EmailChangedConfirmed("a@b.com"),
	}
	seen := map[string]bool{}
	for _, m := range letters {
		if m.Text == "" || m.HTML == "" {
			t.Fatalf("%s: empty body", m.Kind)
		}
		if strings.Contains(m.Subject, "987654") {
			t.Fatalf("%s: code in the subject", m.Kind)
		}
		if !strings.HasPrefix(m.HTML, "<!doctype html>") {
			t.Fatalf("%s: HTML is not a document", m.Kind)
		}
		if len(m.Subject) == 0 || len([]rune(m.Subject)) > 78 {
			t.Fatalf("%s: subject length %d", m.Kind, len([]rune(m.Subject)))
		}
		if seen[m.Subject] {
			t.Fatalf("duplicate subject %q", m.Subject)
		}
		seen[m.Subject] = true
	}
}

func TestUnknownLocationIsOmittedNotInvented(t *testing.T) {
	msg := NewDevice("a@b.com", "iPhone 16 Pro", "iOS", "", time.Now())
	if strings.Contains(msg.HTML, "Местоположение") {
		t.Fatal("an empty location still produced a row")
	}
	if strings.Contains(msg.Text, "Местоположение") {
		t.Fatal("an empty location still produced a text row")
	}
	withCity := NewDevice("a@b.com", "iPhone 16 Pro", "iOS", "Москва, Россия", time.Now())
	if !strings.Contains(withCity.HTML, "Москва, Россия") {
		t.Fatal("a known location was dropped")
	}
}

func TestUsernameIsEscapedInHTML(t *testing.T) {
	msg := Welcome("a@b.com", `anna<script>alert(1)</script>`, time.Now())
	if strings.Contains(msg.HTML, "<script>alert(1)</script>") {
		t.Fatal("username was interpolated as markup")
	}
}

func TestRenderedMessageIsMultipartAlternative(t *testing.T) {
	from := &mail.Address{Address: "nexus@example.org", Name: "NEXUS"}
	raw, err := renderMessage(from, OTP("anna@example.org", "482915", 15*time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	parsed, err := mail.ReadMessage(strings.NewReader(string(raw)))
	if err != nil {
		t.Fatalf("message does not parse: %v", err)
	}
	if got := parsed.Header.Get("Message-ID"); !strings.HasPrefix(got, "<") || !strings.HasSuffix(got, ">") {
		t.Fatalf("Message-ID = %q", got)
	}
	if got := parsed.Header.Get("Auto-Submitted"); got != "auto-generated" {
		t.Fatalf("Auto-Submitted = %q", got)
	}
	subject, err := new(mime.WordDecoder).DecodeHeader(parsed.Header.Get("Subject"))
	if err != nil || subject != "Код подтверждения NEXUS" {
		t.Fatalf("subject = %q, %v", subject, err)
	}

	mediaType, params, err := mime.ParseMediaType(parsed.Header.Get("Content-Type"))
	if err != nil || mediaType != "multipart/alternative" {
		t.Fatalf("content type = %q, %v", mediaType, err)
	}
	reader := multipart.NewReader(parsed.Body, params["boundary"])

	first, err := reader.NextPart()
	if err != nil {
		t.Fatal(err)
	}
	if first.Header.Get("Content-Type") != "text/plain; charset=utf-8" {
		t.Fatalf("first part is %q, plain text must come first", first.Header.Get("Content-Type"))
	}
	// mime/multipart decodes a quoted-printable part itself and hides the
	// header, so the encoding is asserted on the raw message and the part is
	// read directly.
	if n := strings.Count(string(raw), "Content-Transfer-Encoding: quoted-printable"); n != 2 {
		t.Fatalf("quoted-printable parts = %d, want 2", n)
	}
	text, err := io.ReadAll(first)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(text), "482915") || !strings.Contains(string(text), "NEXUS") {
		t.Fatalf("plain text part is unreadable: %q", string(text))
	}

	second, err := reader.NextPart()
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(second.Header.Get("Content-Type"), "text/html") {
		t.Fatalf("second part is %q", second.Header.Get("Content-Type"))
	}
	html, err := io.ReadAll(second)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(html), "482915") || !strings.Contains(string(html), "Подтвердите адрес") {
		t.Fatal("HTML part lost its content")
	}
	if _, err := reader.NextPart(); err != io.EOF {
		t.Fatal("unexpected third part")
	}
}

func TestQuotedPrintableKeepsLinesShortAndCodeReadable(t *testing.T) {
	body := strings.Repeat("Добро пожаловать в NEXUS. ", 40) + "482915"
	encoded := quotedPrintable(body)
	for _, line := range strings.Split(encoded, "\r\n") {
		if len(line) > 76 {
			t.Fatalf("line of %d characters exceeds the 76 limit", len(line))
		}
	}
	if !strings.Contains(encoded, "482915") {
		t.Fatal("digits must survive quoted-printable verbatim")
	}
	if strings.Contains(encoded, "Добро") {
		t.Fatal("Cyrillic was left unencoded")
	}
}
