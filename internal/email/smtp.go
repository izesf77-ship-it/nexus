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
		return classify(err, "greet")
	}
	defer client.Close()

	if s.cfg.SMTPTLS == "starttls" {
		if ok, _ := client.Extension("STARTTLS"); !ok {
			return &DeliveryError{Permanent: true, Code: "starttls_unavailable"}
		}
		if err := client.StartTLS(tlsConfig); err != nil {
			return classify(err, "tls")
		}
	}
	if s.cfg.SMTPUsername != "" {
		ok, mechs := client.Extension("AUTH")
		if !ok {
			return &DeliveryError{Permanent: true, Code: "auth_unavailable"}
		}
		auth := pickAuth(mechs, s.cfg.SMTPUsername, s.cfg.SMTPPassword, s.cfg.SMTPHost)
		if auth == nil {
			// Saying which mechanisms were offered would help an operator; it
			// would also put server details in a client-visible error, so only
			// the fact that none matched is reported.
			return &DeliveryError{Permanent: true, Code: "auth_unsupported"}
		}
		if err := client.Auth(auth); err != nil {
			return classify(err, "auth")
		}
	}
	if err := client.Mail(from.Address); err != nil {
		return classify(err, "mail")
	}
	if err := client.Rcpt(m.To); err != nil {
		return classify(err, "rcpt")
	}
	w, err := client.Data()
	if err != nil {
		return classify(err, "data")
	}
	if _, err := w.Write(raw); err != nil {
		return classify(err, "data")
	}
	if err := w.Close(); err != nil {
		return classify(err, "data")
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

// pickAuth chooses the strongest mechanism the server actually advertises.
// PLAIN is preferred, then LOGIN, then CRAM-MD5.
//
// LOGIN exists because real providers still ship it alone: Beget, for one,
// advertises "AUTH LOGIN" and answers a PLAIN attempt with 504, which looks
// like a server bug until the mechanism list is read.
func pickAuth(mechanisms, username, password, host string) smtp.Auth {
	for _, m := range strings.Fields(strings.ToUpper(mechanisms)) {
		switch m {
		case "PLAIN":
			return smtp.PlainAuth("", username, password, host)
		case "LOGIN":
			return &loginAuth{username: username, password: password}
		case "CRAM-MD5":
			return smtp.CRAMMD5Auth(username, password)
		}
	}
	return nil
}

// loginAuth implements the LOGIN mechanism. It was never published as an RFC
// and lives only as a de-facto standard, but the exchange is trivial: the
// server asks for the username, then for the password, both base64.
type loginAuth struct {
	username string
	password string
}

func (a *loginAuth) Start(*smtp.ServerInfo) (string, []byte, error) {
	return "LOGIN", nil, nil
}

func (a *loginAuth) Next(fromServer []byte, more bool) ([]byte, error) {
	if !more {
		return nil, nil
	}
	switch strings.ToLower(strings.TrimSpace(string(fromServer))) {
	case "username:", "username":
		return []byte(a.username), nil
	case "password:", "password":
		return []byte(a.password), nil
	default:
		return nil, fmt.Errorf("smtp: unexpected LOGIN challenge %q", fromServer)
	}
}

// classify records both the SMTP reply code and the phase it arrived in.
// The phase is what tells a rejected recipient from a rejected password: both
// are 5xx, but only the first says anything about the address.
func classify(err error, phase string) error {
	var protoErr *textproto.Error
	if ok := asTextProto(err, &protoErr); ok {
		return &DeliveryError{
			Permanent: protoErr.Code >= 500 && protoErr.Code < 600,
			Code:      strconv.Itoa(protoErr.Code),
			Phase:     phase,
			Err:       err,
		}
	}
	return &DeliveryError{Code: "smtp", Phase: phase, Err: err}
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
//
// Both parts are quoted-printable. The letters are Russian, and 8bit bodies
// survive only as long as every relay in the path agrees to keep them 8bit;
// quoted-printable is 7-bit on the wire and therefore survives anything,
// including an old corporate gateway that would otherwise mangle the code
// itself. The code stays readable to a human reading the raw message — QP
// leaves digits and Latin letters alone.
func renderMessage(from *mail.Address, m Message) ([]byte, error) {
	var boundaryBytes [16]byte
	if _, err := rand.Read(boundaryBytes[:]); err != nil {
		return nil, err
	}
	boundary := "nexus-" + hex.EncodeToString(boundaryBytes[:])
	messageID := "<" + hex.EncodeToString(boundaryBytes[:]) + "@" + messageIDDomain(from.Address) + ">"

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
	writeHeader("Message-ID", messageID)
	writeHeader("MIME-Version", "1.0")
	writeHeader("Content-Type", "multipart/alternative; boundary=\""+boundary+"\"")
	writeHeader("Content-Language", "ru")
	writeHeader("Auto-Submitted", "auto-generated")
	writeHeader("X-Auto-Response-Suppress", "All")
	b.WriteString("\r\n")

	b.WriteString("--" + boundary + "\r\n")
	b.WriteString("Content-Type: text/plain; charset=utf-8\r\n")
	b.WriteString("Content-Transfer-Encoding: quoted-printable\r\n\r\n")
	b.WriteString(quotedPrintable(m.Text))
	b.WriteString("\r\n")

	if m.HTML != "" {
		b.WriteString("--" + boundary + "\r\n")
		b.WriteString("Content-Type: text/html; charset=utf-8\r\n")
		b.WriteString("Content-Transfer-Encoding: quoted-printable\r\n\r\n")
		b.WriteString(quotedPrintable(m.HTML))
		b.WriteString("\r\n")
	}
	b.WriteString("--" + boundary + "--\r\n")
	return []byte(b.String()), nil
}

// messageIDDomain uses the sender's domain, so the identifier is plausible to
// a receiver that checks it against the From header. A missing domain falls
// back to localhost, which is legal inside a Message-ID.
func messageIDDomain(address string) string {
	if at := strings.LastIndex(address, "@"); at >= 0 && at+1 < len(address) {
		return address[at+1:]
	}
	return "localhost"
}

func normalizeCRLF(s string) string {
	s = strings.ReplaceAll(s, "\r\n", "\n")
	s = strings.ReplaceAll(s, "\r", "\n")
	return strings.ReplaceAll(s, "\n", "\r\n")
}

// quotedPrintable encodes a body per RFC 2045: bytes outside printable ASCII,
// the equals sign, and trailing whitespace are escaped; lines are folded with
// a soft break so no line exceeds 76 characters.
func quotedPrintable(s string) string {
	s = normalizeCRLF(s)
	var b strings.Builder
	line := 0
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c == '\r' && i+1 < len(s) && s[i+1] == '\n' {
			b.WriteString("\r\n")
			i++
			line = 0
			continue
		}
		var token string
		switch {
		case c == '=':
			token = "=3D"
		case c == ' ' || c == '\t':
			// Whitespace at the end of a line would be stripped by a
			// transport agent, so it must be encoded.
			atEnd := i+1 == len(s) || (s[i+1] == '\r' && i+2 < len(s) && s[i+2] == '\n')
			if atEnd {
				token = "=" + hexByte(c)
			} else {
				token = string(c)
			}
		case c < 32 || c > 126:
			token = "=" + hexByte(c)
		default:
			token = string(c)
		}
		if line+len(token) > 73 {
			b.WriteString("=\r\n")
			line = 0
		}
		b.WriteString(token)
		line += len(token)
	}
	return b.String()
}

func hexByte(c byte) string {
	const digits = "0123456789ABCDEF"
	return string([]byte{digits[c>>4], digits[c&0x0F]})
}
