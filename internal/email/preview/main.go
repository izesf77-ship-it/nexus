// Command preview renders the letters to HTML and text files for visual
// review. It is a development tool, not part of the server.
package main

import (
	"os"
	"time"

	"github.com/nexusgram/nexus/internal/email"
)

func main() {
	dir := os.Getenv("OUT")
	if dir == "" {
		dir = "/tmp/emailpreview"
	}
	_ = os.MkdirAll(dir, 0o755)
	msgs := map[string]email.Message{
		"otp":      email.OTP("anna@example.org", "482915", 15*time.Minute),
		"welcome":  email.Welcome("anna@example.org", "anna", time.Now()),
		"newdev":   email.NewDevice("anna@example.org", "iPhone 16 Pro", "iOS 27", "Москва, Россия", time.Now()),
		"security": email.SecurityChanged("anna@example.org", "Ключ восстановления перевыпущен", time.Now()),
	}
	for name, m := range msgs {
		_ = os.WriteFile(dir+"/"+name+".html", []byte(m.HTML), 0o644)
		_ = os.WriteFile(dir+"/"+name+".txt", []byte(m.Text), 0o644)
	}
}
