package email

import (
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/hex"
	"fmt"
	"mime"
	"net"
	"net/mail"
	"net/smtp"
	"net/textproto"
	"strconv"
	"strings"
	"time"
)

// SMTP is a plain RFC 5321 client with STARTTLS or implicit TLS. It is
// deliberately small: no connection pool, no background queue. Registration
// waits for the provider, so a delivery failure is visible to the person who
// asked for the code instead of disappearing into a queue.
type SMTP struct {
	cfg Config
}

func NewSMTP(cfg Config) *SMTP { return &SMTP{cfg: cfg} }

func (s *SMTP) Name() string { return "smtp" }

func (s *SMTP) Send(ctx context.Context, m Message) error {
	if err := validateMessage(m); err != nil {
		return &DeliveryError{Permanent: true, Code: "invalid_message", Err: err}
	}
	from, err := s.fromAddress()
	if err != nil {
		return &DeliveryError{Permanent: true, Code: "invalid_from", Err: err}
	}
	raw, err := renderMessage(from, m)
	if err != nil {
		return &DeliveryError{Permanent: true, Code: "render", Err: err}
	}

	timeout := s.cfg.Timeout
	if timeout <= 0 {
		timeout = 10 * time.Second
	}
	deadline := time.Now().Add(timeout)
	if d, ok := ctx.Deadline(); ok && d.Before(deadline) {
		deadline = d
	}

	addr := net.JoinHostPort(s.cfg.SMTPHost, strconv.Itoa(s.cfg.SMTPPort))
	dialer := &net.Dialer{Timeout: timeout}
	conn, err := dialer.DialContext(ctx, "tcp", addr)
	if err != nil {
		return &DeliveryError{Code: "connect", Err: err}
	}
	_ = conn.SetDeadline(deadline)
	defer conn.Close()

	tlsConfig := &tls.Config{ServerName: s.cfg.SMTPHost, MinVersion: tls.VersionTLS12}
	if s.cfg.SMTPTLS == "tls" {
		tlsConn := tls.Client(conn, tlsConfig)
		if err := tlsConn.HandshakeContext(ctx); err != nil {
			return &DeliveryError{Code: "tls", Err: err}
		}
		conn = tlsConn
	}

	client, err := smtp.NewClient(conn, s.cfg.SMTPHost)
	if err != nil {
		return classify(err)
	}
	defer client.Close()

	if s.cfg.SMTPTLS == "starttls" {
		if ok, _ := client.Extension("STARTTLS"); !ok {
			return &DeliveryError{Permanent: true, Code: "starttls_unavailable"}
		}
		if err := client.StartTLS(tlsConfig); err != nil {
			return classify(err)
		}
	}
	if s.cfg.SMTPUsername != "" {
		if ok, _ := client.Extension("AUTH"); !ok {
			return &DeliveryError{Permanent: true, Code: "auth_unavailable"}
		}
		auth := smtp.PlainAuth("", s.cfg.SMTPUsername, s.cfg.SMTPPassword, s.cfg.SMTPHost)
		if err := client.Auth(auth); err != nil {
			return classify(err)
		}
	}
	if err := client.Mail(from.Address); err != nil {
		return classify(err)
	}
	if err := client.Rcpt(m.To); err != nil {
		return classify(err)
	}
	w, err := client.Data()
	if err != nil {
		return classify(err)
	}
	if _, err := w.Write(raw); err != nil {
		return classify(err)
	}
	if err := w.Close(); err != nil {
		return classify(err)
	}
	if err := client.Quit(); err != nil {
		// The message was accepted before QUIT; a failed goodbye is not a
		// delivery failure.
		return nil
	}
	return nil
}

func (s *SMTP) fromAddress() (*mail.Address, error) {
	addr, err := mail.ParseAddress(s.cfg.From)
	if err != nil {
		return nil, err
	}
	if s.cfg.FromName != "" && addr.Name == "" {
		addr.Name = s.cfg.FromName
	}
	return addr, nil
}

func validateMessage(m Message) error {
	if strings.TrimSpace(m.To) == "" || strings.ContainsAny(m.To, "\r\n") {
		return fmt.Errorf("invalid recipient")
	}
	if strings.TrimSpace(m.Subject) == "" || strings.ContainsAny(m.Subject, "\r\n") {
		return fmt.Errorf("invalid subject")
	}
	if strings.TrimSpace(m.Text) == "" {
		return fmt.Errorf("empty body")
	}
	return nil
}

func classify(err error) error {
	var protoErr *textproto.Error
	if ok := asTextProto(err, &protoErr); ok {
		return &DeliveryError{
			Permanent: protoErr.Code >= 500 && protoErr.Code < 600,
			Code:      strconv.Itoa(protoErr.Code),
			Err:       err,
		}
	}
	return &DeliveryError{Code: "smtp", Err: err}
}

func asTextProto(err error, target **textproto.Error) bool {
	for err != nil {
		if e, ok := err.(*textproto.Error); ok {
			*target = e
			return true
		}
		u, ok := err.(interface{ Unwrap() error })
		if !ok {
			return false
		}
		err = u.Unwrap()
	}
	return false
}

// renderMessage produces a multipart/alternative message with CRLF endings.
// Header values are encoded, so a Russian subject or display name is legal.
func renderMessage(from *mail.Address, m Message) ([]byte, error) {
	var boundaryBytes [16]byte
	if _, err := rand.Read(boundaryBytes[:]); err != nil {
		return nil, err
	}
	boundary := "nexus-" + hex.EncodeToString(boundaryBytes[:])

	var b strings.Builder
	writeHeader := func(k, v string) {
		b.WriteString(k)
		b.WriteString(": ")
		b.WriteString(v)
		b.WriteString("\r\n")
	}
	writeHeader("From", from.String())
	writeHeader("To", (&mail.Address{Address: m.To}).String())
	writeHeader("Subject", mime.QEncoding.Encode("utf-8", m.Subject))
	writeHeader("Date", time.Now().UTC().Format(time.RFC1123Z))
	writeHeader("MIME-Version", "1.0")
	writeHeader("Content-Type", "multipart/alternative; boundary=\""+boundary+"\"")
	writeHeader("Auto-Submitted", "auto-generated")
	b.WriteString("\r\n")

	b.WriteString("--" + boundary + "\r\n")
	b.WriteString("Content-Type: text/plain; charset=utf-8\r\n")
	b.WriteString("Content-Transfer-Encoding: 8bit\r\n\r\n")
	b.WriteString(normalizeCRLF(m.Text))
	b.WriteString("\r\n")

	if m.HTML != "" {
		b.WriteString("--" + boundary + "\r\n")
		b.WriteString("Content-Type: text/html; charset=utf-8\r\n")
		b.WriteString("Content-Transfer-Encoding: 8bit\r\n\r\n")
		b.WriteString(normalizeCRLF(m.HTML))
		b.WriteString("\r\n")
	}
	b.WriteString("--" + boundary + "--\r\n")
	return []byte(b.String()), nil
}

func normalizeCRLF(s string) string {
	s = strings.ReplaceAll(s, "\r\n", "\n")
	return strings.ReplaceAll(s, "\n", "\r\n")
}
