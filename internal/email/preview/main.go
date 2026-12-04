// Command preview renders every letter to HTML and text files for visual
// review. It is a development tool, not part of the server.
//
// The set is deliberately complete: a template that is not in this list is a
// template nobody looks at until it is already in someone's inbox.
package main

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"time"

	"github.com/nexusgram/nexus/internal/email"
)

func main() {
	dir := os.Getenv("OUT")
	if dir == "" {
		dir = "/tmp/emailpreview"
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}

	// A fixed moment keeps two runs comparable: a screenshot diff should show
	// a design change, not the clock.
	at := time.Date(2026, 12, 5, 14, 32, 0, 0, time.UTC)

	msgs := map[string]email.Message{
		"01-otp":                     email.OTP("anna@example.org", "482915", 15*time.Minute),
		"02-otp-resent":              email.ResentOTP("anna@example.org", "731204", 15*time.Minute),
		"03-welcome":                 email.Welcome("anna@example.org", "anna", at),
		"04-new-device":              email.NewDevice("anna@example.org", "iPhone 16 Pro", "iOS 27", "Москва, Россия", at),
		"05-session-ended":           email.SessionEnded("anna@example.org", "iPad Air", at),
		"06-security-changed":        email.SecurityChanged("anna@example.org", "Ключ восстановления перевыпущен", at),
		"07-account-recovered":       email.AccountRecovered("anna@example.org", "iPhone 16 Pro", "Москва, Россия", at),
		"08-existing-account":        email.ExistingAccount("anna@example.org"),
		"09-address-unavailable":     email.AddressUnavailable("anna@example.org"),
		"10-email-change-requested":  email.EmailChangeRequested("anna@example.org", "n***@example.org"),
		"11-email-changed-notice":    email.EmailChangedNotice("anna@example.org", "n***@example.org"),
		"12-email-changed-confirmed": email.EmailChangedConfirmed("anna@example.org"),
	}

	names := make([]string, 0, len(msgs))
	for name := range msgs {
		names = append(names, name)
	}
	sort.Strings(names)

	for _, name := range names {
		m := msgs[name]
		if err := os.WriteFile(filepath.Join(dir, name+".html"), []byte(m.HTML), 0o644); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		if err := os.WriteFile(filepath.Join(dir, name+".txt"), []byte(m.Text), 0o644); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		fmt.Printf("%-28s %-42s %d bytes\n", name, m.Subject, len(m.HTML))
	}
}
