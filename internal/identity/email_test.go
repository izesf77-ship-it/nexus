package identity

import "testing"

func TestParseNormalisesProviderRules(t *testing.T) {
	cases := []struct {
		in         string
		display    string
		normalized string
	}{
		// Gmail ignores dots and tags.
		{"Anna.Maria+nexus@Gmail.com", "anna.maria+nexus@gmail.com", "annamaria@gmail.com"},
		{"a.b@googlemail.com", "a.b@googlemail.com", "ab@gmail.com"},
		// Dots are significant at Outlook; tags are not.
		{"a.b+tag@outlook.com", "a.b+tag@outlook.com", "a.b@outlook.com"},
		{"ab@outlook.com", "ab@outlook.com", "ab@outlook.com"},
		// iCloud keeps dots.
		{"a.b+tag@icloud.com", "a.b+tag@icloud.com", "a.b@icloud.com"},
		// An unknown domain keeps everything after the plus: it may be a real
		// mailbox, and merging two people would be a bug.
		{"a+tag@example.org", "a+tag@example.org", "a+tag@example.org"},
		{"A.B@Example.ORG", "a.b@example.org", "a.b@example.org"},
		// IDN domains become punycode.
		{"anna@пример.рф", "anna@xn--e1afmkfd.xn--p1ai", "anna@xn--e1afmkfd.xn--p1ai"},
	}
	for _, tc := range cases {
		got, err := Parse(tc.in)
		if err != nil {
			t.Fatalf("Parse(%q): %v", tc.in, err)
		}
		if got.Display != tc.display || got.Normalized != tc.normalized {
			t.Fatalf("Parse(%q) = %q / %q, want %q / %q",
				tc.in, got.Display, got.Normalized, tc.display, tc.normalized)
		}
	}
}

func TestParseRejects(t *testing.T) {
	bad := []string{
		"", "anna", "@example.com", "anna@", "anna@@example.com",
		"anna@example", "anna@-example.com", "anna@example-.com",
		"anna..b@example.com", ".anna@example.com", "anna.@example.com",
		"anna b@example.com", "anna@exa mple.com", "anna@example.c",
		"anna@127.0.0.1", "anna@[127.0.0.1]",
		"\"anna\"@example.com",
	}
	for _, in := range bad {
		if _, err := Parse(in); err == nil {
			t.Fatalf("Parse(%q) succeeded, want error", in)
		}
	}
	long := make([]byte, 65)
	for i := range long {
		long[i] = 'a'
	}
	if _, err := Parse(string(long) + "@example.com"); err == nil {
		t.Fatal("65-character local part accepted")
	}
}

func TestParseDoesNotMergeDifferentPeople(t *testing.T) {
	// The same local part with a dot is a different mailbox at these providers.
	pairs := [][2]string{
		{"a.b@outlook.com", "ab@outlook.com"},
		{"a.b@icloud.com", "ab@icloud.com"},
		{"a.b@example.org", "ab@example.org"},
	}
	for _, p := range pairs {
		a, err := Parse(p[0])
		if err != nil {
			t.Fatal(err)
		}
		b, err := Parse(p[1])
		if err != nil {
			t.Fatal(err)
		}
		if a.Normalized == b.Normalized {
			t.Fatalf("%s and %s collapsed to %s", p[0], p[1], a.Normalized)
		}
	}
}

func TestMask(t *testing.T) {
	for _, tc := range []struct{ in, want string }{
		{"anna@example.com", "a***@example.com"},
		{"a@example.com", "a***@example.com"},
		{"anna.maria@gmail.com", "a***@gmail.com"},
		{"broken", "***"},
	} {
		if got := Mask(tc.in); got != tc.want {
			t.Fatalf("Mask(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestDisposable(t *testing.T) {
	if !IsDisposable("mailinator.com") || !IsDisposable("x.mailinator.com") {
		t.Fatal("mailinator not detected")
	}
	if IsDisposable("gmail.com") || IsDisposable("example.org") {
		t.Fatal("normal domain flagged")
	}
	AddDisposableDomains([]string{"throwaway.example"})
	if !IsDisposable("a.throwaway.example") {
		t.Fatal("configured domain not detected")
	}
}

func TestOTP(t *testing.T) {
	seen := map[string]bool{}
	for i := 0; i < 200; i++ {
		code, err := GenerateOTP()
		if err != nil {
			t.Fatal(err)
		}
		if !ValidOTPShape(code) {
			t.Fatalf("generated %q, not six digits", code)
		}
		seen[code] = true
	}
	if len(seen) < 150 {
		t.Fatalf("only %d distinct codes in 200 draws", len(seen))
	}
	for _, bad := range []string{"", "12345", "1234567", "12345a", " 123456"} {
		if ValidOTPShape(bad) {
			t.Fatalf("ValidOTPShape(%q) = true", bad)
		}
	}
}

func TestOTPIsBoundToIntentAndPepper(t *testing.T) {
	pepper := []byte("test-pepper")
	code := "123456"
	hash := HashOTP(pepper, "intent-a", code)
	if !VerifyOTP(pepper, "intent-a", code, hash) {
		t.Fatal("valid code rejected")
	}
	if VerifyOTP(pepper, "intent-b", code, hash) {
		t.Fatal("code accepted for another intent")
	}
	if VerifyOTP([]byte("other"), "intent-a", code, hash) {
		t.Fatal("code accepted with another pepper")
	}
	if VerifyOTP(pepper, "intent-a", "654321", hash) {
		t.Fatal("wrong code accepted")
	}
	if VerifyOTP(pepper, "intent-a", code, nil) {
		t.Fatal("empty hash accepted")
	}
}
