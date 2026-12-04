// Package identity owns the rules for what counts as the same email address.
//
// The address is never a public identifier: usernames are. Email exists to
// prove that a person controls a mailbox, and to make one mailbox equal one
// account. That second job is why normalization has to be conservative.
//
// Lowercasing the domain is always safe. Lowercasing the local part is what
// every large provider does in practice, and treating Anna@example.com and
// anna@example.com as different people would be worse than the alternative.
// Everything beyond that is provider-specific:
//
//   - Gmail ignores dots and everything after '+' in the local part.
//   - Outlook, iCloud, Yahoo, Proton and Fastmail honour '+' subaddressing but
//     treat dots as significant, so a.b@outlook.com and ab@outlook.com can be
//     two different people.
//   - For every other domain nothing is stripped. A '+' there may be a real
//     character in someone's mailbox, and collapsing addresses that belong to
//     different people is a security bug, not a convenience.
package identity

import (
	"fmt"
	"net"
	"strings"

	"golang.org/x/net/idna"
)

// Address is a parsed email. Display is what the user typed (lowercased) and
// what mail is sent to; Normalized is the uniqueness key.
type Address struct {
	Display    string
	Normalized string
	Local      string
	Domain     string
}

// MaxEmailLength is the SMTP path limit from RFC 5321.
const MaxEmailLength = 254

// Parse validates an address and returns both forms. It accepts international
// domains and converts them to punycode, because a mailbox at пример.рф is a
// real mailbox even though the SMTP envelope is ASCII.
func Parse(raw string) (Address, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return Address{}, fmt.Errorf("email is required")
	}
	if len(s) > MaxEmailLength {
		return Address{}, fmt.Errorf("email is longer than %d characters", MaxEmailLength)
	}
	if strings.ContainsAny(s, " \t\r\n\x00") {
		return Address{}, fmt.Errorf("email contains whitespace")
	}
	at := strings.LastIndexByte(s, '@')
	if at <= 0 || at == len(s)-1 || strings.Count(s, "@") != 1 {
		return Address{}, fmt.Errorf("email must contain one @ with a local part and a domain")
	}
	local, domain := s[:at], s[at+1:]
	local = strings.ToLower(local)
	if len(local) > 64 {
		return Address{}, fmt.Errorf("email local part is longer than 64 characters")
	}
	if !validLocal(local) {
		return Address{}, fmt.Errorf("email local part contains unsupported characters")
	}
	domain, err := normalizeDomain(domain)
	if err != nil {
		return Address{}, err
	}
	canonicalLocal, canonicalDomain := providerRules(local, domain)
	if canonicalLocal == "" {
		return Address{}, fmt.Errorf("email local part is empty after normalization")
	}
	return Address{
		Display:    local + "@" + domain,
		Normalized: canonicalLocal + "@" + canonicalDomain,
		Local:      local,
		Domain:     domain,
	}, nil
}

// validLocal implements the dot-atom form of RFC 5322. Quoted local parts are
// rejected: they are vanishingly rare, and accepting them would mean writing a
// parser whose edge cases nobody tests.
func validLocal(local string) bool {
	if local == "" || local[0] == '.' || local[len(local)-1] == '.' || strings.Contains(local, "..") {
		return false
	}
	for i := 0; i < len(local); i++ {
		c := local[i]
		switch {
		case c >= 'a' && c <= 'z', c >= '0' && c <= '9':
		case strings.ContainsRune("!#$%&'*+-/=?^_`{|}~.", rune(c)):
		default:
			return false
		}
	}
	return true
}

func normalizeDomain(domain string) (string, error) {
	domain = strings.ToLower(strings.TrimSuffix(domain, "."))
	if domain == "" {
		return "", fmt.Errorf("email domain is empty")
	}
	if !isASCII(domain) {
		ascii, err := idna.Lookup.ToASCII(domain)
		if err != nil {
			return "", fmt.Errorf("email domain is not a valid international domain")
		}
		domain = ascii
	}
	if len(domain) > 253 {
		return "", fmt.Errorf("email domain is too long")
	}
	labels := strings.Split(domain, ".")
	if len(labels) < 2 {
		return "", fmt.Errorf("email domain must contain a dot")
	}
	for _, label := range labels {
		if label == "" || len(label) > 63 {
			return "", fmt.Errorf("email domain has an empty or oversized label")
		}
		if label[0] == '-' || label[len(label)-1] == '-' {
			return "", fmt.Errorf("email domain label cannot start or end with a hyphen")
		}
		for i := 0; i < len(label); i++ {
			c := label[i]
			if !(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') && c != '-' {
				return "", fmt.Errorf("email domain contains unsupported characters")
			}
		}
	}
	tld := labels[len(labels)-1]
	if len(tld) < 2 {
		return "", fmt.Errorf("email domain has an invalid top-level domain")
	}
	if !strings.HasPrefix(tld, "xn--") && !allLetters(tld) {
		return "", fmt.Errorf("email domain has an invalid top-level domain")
	}
	if ip := net.ParseIP(domain); ip != nil {
		return "", fmt.Errorf("IP addresses are not valid email domains")
	}
	return domain, nil
}

func isASCII(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] >= 0x80 {
			return false
		}
	}
	return true
}

func allLetters(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] < 'a' || s[i] > 'z' {
			return false
		}
	}
	return true
}

// providerRules maps a (local, domain) pair to the canonical pair used for
// uniqueness. The display address keeps the dots and the tag, so mail is still
// delivered to the mailbox the person actually typed.
func providerRules(local, domain string) (string, string) {
	switch domain {
	case "gmail.com", "googlemail.com":
		return stripDots(stripPlus(local)), "gmail.com"
	case "outlook.com", "hotmail.com", "live.com", "msn.com", "outlook.jp", "hotmail.co.uk":
		return stripPlus(local), domain
	case "icloud.com", "me.com", "mac.com":
		return stripPlus(local), domain
	case "yahoo.com", "yahoo.co.uk", "yahoo.co.jp", "ymail.com", "rocketmail.com":
		return stripPlus(local), domain
	case "proton.me", "protonmail.com", "pm.me":
		return stripPlus(local), domain
	case "fastmail.com", "fastmail.fm":
		return stripPlus(local), domain
	default:
		return local, domain
	}
}

func stripPlus(local string) string {
	if i := strings.IndexByte(local, '+'); i >= 0 {
		return local[:i]
	}
	return local
}

func stripDots(local string) string {
	return strings.ReplaceAll(local, ".", "")
}

// Mask returns a form safe to show on a screen or put in a log: the first
// character of the local part, a fixed run of asterisks, and the domain.
// Fixed-length asterisks avoid leaking the length of the local part.
func Mask(email string) string {
	at := strings.LastIndexByte(email, '@')
	if at <= 0 || at == len(email)-1 {
		return "***"
	}
	local, domain := email[:at], email[at+1:]
	first := string([]rune(local)[0])
	return first + "***@" + domain
}

// Domain returns the lowercased domain of an already-validated address.
func Domain(email string) string {
	at := strings.LastIndexByte(email, '@')
	if at < 0 || at == len(email)-1 {
		return ""
	}
	return strings.ToLower(email[at+1:])
}

// disposableDomains is a starter list, not a claim of completeness. Throwaway
// providers appear faster than any static list; the list is a risk signal that
// raises friction, never the only reason an account is refused.
var disposableDomains = map[string]struct{}{}

func init() {
	for _, d := range []string{
		"10minutemail.com", "10minutemail.net", "20minutemail.com", "33mail.com",
		"anonbox.net", "burnermail.io", "discard.email", "discardmail.com",
		"dispostable.com", "dropmail.me", "emailondeck.com", "fakeinbox.com",
		"fakemail.net", "getairmail.com", "getnada.com", "guerrillamail.biz",
		"guerrillamail.com", "guerrillamail.de", "guerrillamail.info",
		"guerrillamail.net", "guerrillamail.org", "harakirimail.com",
		"inboxkitten.com", "jetable.org", "mailcatch.com", "maildrop.cc",
		"mailinator.com", "mailinator.net", "mailinator2.com", "mailnesia.com",
		"mailsac.com", "mintemail.com", "moakt.com", "mohmal.com",
		"mytrashmail.com", "nada.email", "sharklasers.com", "spam4.me",
		"spamgourmet.com", "spamgourmet.net", "spamgourmet.org", "temp-mail.io",
		"temp-mail.org", "tempail.com", "tempinbox.com", "tempmail.com",
		"tempmail.dev", "tempmail.net", "tempmailo.com", "tempr.email",
		"throwawaymail.com", "trashmail.com", "trashmail.de", "trashmail.net",
		"trashmail.org", "trbvm.com", "yopmail.com", "yopmail.fr", "yopmail.net",
		"mail.tm", "mail.gw", "cock.li", "tutanota.de", "proxymail.eu",
		"mytemp.email", "burnermail.com", "emailfake.com", "generator.email",
		"tempemail.com", "tempemail.net", "throwam.com", "mailpoof.com",
	} {
		disposableDomains[d] = struct{}{}
	}
}

// IsDisposable reports whether the domain is a known throwaway provider.
// Subdomains of a listed domain are included, because many of these services
// hand out addresses under random subdomains.
func IsDisposable(domain string) bool {
	domain = strings.ToLower(strings.TrimSuffix(domain, "."))
	if _, ok := disposableDomains[domain]; ok {
		return true
	}
	for d := range disposableDomains {
		if strings.HasSuffix(domain, "."+d) {
			return true
		}
	}
	return false
}

// AddDisposableDomains lets deployment add domains from a file without a new
// build. It is called once at startup.
func AddDisposableDomains(domains []string) {
	for _, d := range domains {
		d = strings.ToLower(strings.TrimSpace(d))
		if d != "" && strings.Contains(d, ".") {
			disposableDomains[d] = struct{}{}
		}
	}
}
