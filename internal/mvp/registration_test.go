package mvp

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/nexusgram/nexus/internal/email"
)

// registrationBody builds a complete, valid request. Tests that expect a
// refusal still need a request that would otherwise be accepted, otherwise the
// refusal proves nothing.
func (e *env) registrationBody(username, address string) map[string]any {
	e.t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		e.t.Fatal(err)
	}
	_, raw := testRecoveryKey(e.t)
	return map[string]any{
		"email":              address,
		"username":           username,
		"display_name":       strings.Title(username),
		"account_public_key": base64.StdEncoding.EncodeToString(pub),
		"recovery": map[string]any{
			"scheme":      recoverySchemeHKDF,
			"auth_secret": base64.StdEncoding.EncodeToString(testAuthSecret(raw, username)),
			"escrow":      testSealEscrow(e.t, priv.Seed(), username, raw),
		},
		"device": map[string]any{
			"device_id": newULID(),
			"platform":  "ios",
			"name":      "Test iPhone",
		},
	}
}

// startIntent creates a registration and returns its id. It does not verify.
func (e *env) startIntent(username, address string) string {
	e.t.Helper()
	var out registrationStartResponse
	e.do(http.MethodPost, "/v1/registrations", "", "", e.registrationBody(username, address),
		http.StatusAccepted, &out)
	return out.IntentID
}

func TestRegistrationEmailToFirstMessage(t *testing.T) {
	e := newEnv(t)
	alice := e.registerWithEmail("alice_mail", "alice.mail@example.org")
	bob := e.registerWithEmail("bob_mail", "bob.mail@example.org")

	a := e.login(alice, newULID(), "Alice iPhone")
	b := e.login(bob, newULID(), "Bob iPhone")

	var chat Chat
	e.do(http.MethodPost, "/v1/chats/direct", a.Token, a.ID,
		map[string]any{"peer_id": bob.UserID}, http.StatusOK, &chat)
	var sent struct {
		ChatSeq int64 `json:"chat_seq"`
	}
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", a.Token, a.ID,
		map[string]any{"client_msg_id": uuid.NewString(), "type": "mls_application",
			"payload": map[string]any{"ciphertext_hex": "cafe"}}, http.StatusCreated, &sent)
	if sent.ChatSeq != 1 {
		t.Fatalf("chat seq = %d", sent.ChatSeq)
	}
	var sync struct {
		Events []json.RawMessage `json:"events"`
	}
	e.do(http.MethodGet, "/v1/sync?since_seq=0", b.Token, b.ID, nil, http.StatusOK, &sync)
	if len(sync.Events) != 1 {
		t.Fatalf("bob received %d events, want 1", len(sync.Events))
	}
}

// Registration is two letters, and they must be different: the code that
// proves the mailbox, then the welcome that says the account exists. A test
// that only reads the code would not notice if the welcome stopped being sent.
func TestRegistrationSendsCodeThenWelcome(t *testing.T) {
	e := newEnv(t)
	address := "letters@example.org"
	e.registerWithEmail("letters_user", address)

	var subjects []string
	var welcome string
	for _, m := range e.mail.Messages() {
		if !strings.EqualFold(m.To, address) {
			continue
		}
		subjects = append(subjects, m.Subject)
		if m.Subject == "Аккаунт NEXUS создан" {
			welcome = m.Text
		}
	}
	if len(subjects) != 2 {
		t.Fatalf("letters = %v, want code and welcome", subjects)
	}
	if subjects[0] != "Код подтверждения NEXUS" {
		t.Fatalf("first letter = %q", subjects[0])
	}
	if welcome == "" {
		t.Fatalf("no welcome letter: %v", subjects)
	}
	if !strings.Contains(welcome, "@letters_user") {
		t.Fatal("welcome letter does not name the account")
	}
}

func TestConcurrentRegistrationsSameEmail(t *testing.T) {
	e := newEnv(t)
	address := "race@example.org"
	id1 := e.startIntent("race_one", address)
	code1 := e.lastCodeFor(address)
	id2 := e.startIntent("race_two", address)
	code2 := e.lastCodeFor(address)
	if code1 == code2 {
		t.Fatal("two intents got the same code; the test cannot distinguish them")
	}

	type result struct {
		status int
		body   []byte
	}
	results := make(chan result, 2)
	var wg sync.WaitGroup
	for _, v := range []struct{ id, code string }{{id1, code1}, {id2, code2}} {
		wg.Add(1)
		go func(id, code string) {
			defer wg.Done()
			status, body := e.postRaw("/v1/registrations/"+id+"/verify", map[string]any{"code": code})
			results <- result{status, body}
		}(v.id, v.code)
	}
	wg.Wait()
	close(results)

	created, conflicts := 0, 0
	for r := range results {
		switch r.status {
		case http.StatusCreated:
			created++
		case http.StatusConflict:
			conflicts++
			if !strings.Contains(string(r.body), "email_taken") {
				t.Fatalf("conflict was not about the email: %s", r.body)
			}
		default:
			t.Fatalf("unexpected status %d: %s", r.status, r.body)
		}
	}
	if created != 1 || conflicts != 1 {
		t.Fatalf("created=%d conflicts=%d, want 1/1", created, conflicts)
	}
	var count int
	if err := e.pool.QueryRow(t.Context(),
		`SELECT count(*) FROM users WHERE email_normalized = $1`, address).Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 1 {
		t.Fatalf("%d accounts for one email", count)
	}
}

func TestWrongExpiredAndReusedOTP(t *testing.T) {
	e := newEnv(t)

	t.Run("wrong code has a budget", func(t *testing.T) {
		id := e.startIntent("wrong_code", "wrong@example.org")
		for i := 0; i < registrationMaxAttempts; i++ {
			e.do(http.MethodPost, "/v1/registrations/"+id+"/verify", "", "",
				map[string]any{"code": "000000"}, http.StatusUnauthorized, nil)
		}
		e.do(http.MethodPost, "/v1/registrations/"+id+"/verify", "", "",
			map[string]any{"code": "000000"}, http.StatusTooManyRequests, nil)
	})

	t.Run("expired code", func(t *testing.T) {
		id := e.startIntent("expired_code", "expired@example.org")
		code := e.lastCodeFor("expired@example.org")
		if _, err := e.pool.Exec(t.Context(),
			`UPDATE registration_intents SET expires_at = now() - interval '1 minute' WHERE id = $1`, id); err != nil {
			t.Fatal(err)
		}
		e.do(http.MethodPost, "/v1/registrations/"+id+"/verify", "", "",
			map[string]any{"code": code}, http.StatusGone, nil)
	})

	t.Run("code cannot be replayed", func(t *testing.T) {
		acc := e.registerWithEmail("replay_code", "replay@example.org")
		if acc.UserID == "" {
			t.Fatal("no account")
		}
		// The intent is consumed; a second verify must not mint anything.
		var id string
		if err := e.pool.QueryRow(t.Context(),
			`SELECT id FROM registration_intents WHERE user_id = $1`, acc.UserID).Scan(&id); err != nil {
			t.Fatal(err)
		}
		e.do(http.MethodPost, "/v1/registrations/"+id+"/verify", "", "",
			map[string]any{"code": "123456"}, http.StatusGone, nil)
	})
}

func TestResendCooldownAndCodeRotation(t *testing.T) {
	e := newEnv(t)
	address := "resend@example.org"
	id := e.startIntent("resend_user", address)
	first := e.lastCodeFor(address)

	e.do(http.MethodPost, "/v1/registrations/"+id+"/resend", "", "", nil, http.StatusTooManyRequests, nil)

	if _, err := e.pool.Exec(t.Context(),
		`UPDATE registration_intents SET last_sent_at = now() - interval '2 minutes' WHERE id = $1`, id); err != nil {
		t.Fatal(err)
	}
	e.do(http.MethodPost, "/v1/registrations/"+id+"/resend", "", "", nil, http.StatusAccepted, nil)
	second := e.lastCodeFor(address)
	if first == second {
		t.Fatal("resend did not rotate the code")
	}

	// A resend is a different letter, not the first one again. If the second
	// letter still says "Добро пожаловать", the person cannot tell whether
	// the old code is dead — and it is.
	var subject, text string
	for _, m := range e.mail.Messages() {
		if strings.EqualFold(m.To, address) {
			subject, text = m.Subject, m.Text
		}
	}
	if subject != "Новый код подтверждения NEXUS" {
		t.Fatalf("resend subject = %q", subject)
	}
	if !strings.Contains(text, "Прежний код больше не действует") {
		t.Fatal("resend letter does not say the old code is dead")
	}

	// The old code must be dead, not merely older.
	e.do(http.MethodPost, "/v1/registrations/"+id+"/verify", "", "",
		map[string]any{"code": first}, http.StatusUnauthorized, nil)
	e.do(http.MethodPost, "/v1/registrations/"+id+"/verify", "", "",
		map[string]any{"code": second}, http.StatusCreated, nil)
}

func TestResendCapPerIntent(t *testing.T) {
	e := newEnv(t)
	address := "cap@example.org"
	id := e.startIntent("cap_user", address)
	for i := 0; i < registrationMaxSends-1; i++ {
		if _, err := e.pool.Exec(t.Context(),
			`UPDATE registration_intents SET last_sent_at = now() - interval '2 minutes' WHERE id = $1`, id); err != nil {
			t.Fatal(err)
		}
		e.do(http.MethodPost, "/v1/registrations/"+id+"/resend", "", "", nil, http.StatusAccepted, nil)
	}
	e.do(http.MethodPost, "/v1/registrations/"+id+"/resend", "", "", nil, http.StatusTooManyRequests, nil)
}

func TestRegistrationLimitPerEmail(t *testing.T) {
	e := newEnv(t)
	address := "limit@example.org"
	for i := 0; i < ruleSignupEmailHour.Limit; i++ {
		e.startIntent(fmt.Sprintf("limit_user_%d", i), address)
	}
	status, body := e.postRaw("/v1/registrations", e.registrationBody("limit_user_x", address))
	if status != http.StatusTooManyRequests {
		t.Fatalf("status %d, want 429: %s", status, body)
	}
}

func TestExistingEmailLooksIdenticalToNewEmail(t *testing.T) {
	e := newEnv(t)
	e.registerWithEmail("taken_name", "taken@example.org")

	start := func(username, address string) map[string]any {
		pub, priv, _ := ed25519.GenerateKey(rand.Reader)
		_, raw := testRecoveryKey(t)
		body := map[string]any{
			"email":              address,
			"username":           username,
			"display_name":       "Person",
			"account_public_key": base64.StdEncoding.EncodeToString(pub),
			"recovery": map[string]any{
				"scheme":      recoverySchemeHKDF,
				"auth_secret": base64.StdEncoding.EncodeToString(testAuthSecret(raw, username)),
				"escrow":      testSealEscrow(t, priv.Seed(), username, raw),
			},
			"device": map[string]any{"device_id": newULID(), "platform": "ios", "name": "iPhone"},
		}
		status, rawBody := e.postRaw("/v1/registrations", body)
		if status != http.StatusAccepted {
			t.Fatalf("status %d: %s", status, rawBody)
		}
		var out map[string]any
		_ = json.Unmarshal(rawBody, &out)
		return out
	}

	before := len(e.mail.Messages())
	takenResp := start("taken_probe", "taken@example.org")
	freeResp := start("free_probe", "free@example.org")
	if len(takenResp) != len(freeResp) {
		t.Fatalf("responses differ in shape: %v vs %v", takenResp, freeResp)
	}
	for k := range takenResp {
		if _, ok := freeResp[k]; !ok {
			t.Fatalf("field %q missing from free response", k)
		}
	}

	// The mailbox owner learns the difference; the caller does not.
	var notice, code bool
	for _, m := range e.mail.Messages()[before:] {
		if strings.EqualFold(m.To, "taken@example.org") {
			if strings.Contains(m.Subject, "уже существует") {
				notice = true
			}
			if strings.Contains(m.Text, "Код подтверждения") {
				code = true
			}
		}
	}
	if !notice || code {
		t.Fatalf("existing address got notice=%v code=%v, want true/false", notice, code)
	}
}

func TestEmailChangeAndOldAddressRelease(t *testing.T) {
	e := newEnv(t)
	acc := e.registerWithEmail("change_user", "change.old@example.org")
	dev := e.login(acc, newULID(), "iPhone")

	var started emailChangeResponse
	e.do(http.MethodPost, "/v1/me/email/change", dev.Token, dev.ID,
		map[string]any{"email": "change.new@example.org"}, http.StatusAccepted, &started)
	code := e.lastCodeFor("change.new@example.org")
	e.do(http.MethodPost, "/v1/me/email/confirm", dev.Token, dev.ID,
		map[string]any{"change_id": started.ChangeID, "code": code}, http.StatusOK, nil)

	var me map[string]any
	e.do(http.MethodGet, "/v1/me/email", dev.Token, dev.ID, nil, http.StatusOK, &me)
	if me["email"] != "change.new@example.org" || me["verified"] != true {
		t.Fatalf("email after change = %+v", me)
	}
	var released bool
	if err := e.pool.QueryRow(t.Context(), `
		SELECT EXISTS (SELECT 1 FROM email_history
		WHERE user_id = $1 AND email_normalized = 'change.old@example.org' AND released_at IS NOT NULL)`,
		acc.UserID).Scan(&released); err != nil {
		t.Fatal(err)
	}
	if !released {
		t.Fatal("old address was not recorded as released")
	}

	// The old mailbox is warned before and after the change.
	var warned, changed bool
	for _, m := range e.mail.Messages() {
		if strings.EqualFold(m.To, "change.old@example.org") {
			if strings.Contains(m.Subject, "Запрошена смена") {
				warned = true
			}
			if strings.Contains(m.Subject, "изменён") {
				changed = true
			}
		}
	}
	if !warned || !changed {
		t.Fatalf("old address warned=%v changed=%v", warned, changed)
	}

	// The released address is free for a new account: no permanent lock.
	second := e.registerWithEmail("change_second", "change.old@example.org")
	if second.UserID == "" || second.UserID == acc.UserID {
		t.Fatal("released address did not produce a separate account")
	}
}

func TestLegacyAccountWithoutEmailStillLogsIn(t *testing.T) {
	e := newEnv(t)
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	salt := randomBytes(16)
	userID := newULID()
	username := "legacy_user"
	if _, err := e.pool.Exec(t.Context(), `
		INSERT INTO users (id, username, display_name, recovery_hash, recovery_salt, recovery_scheme, status)
		VALUES ($1, $2, 'Legacy', $3, $4, 'legacy', 'active')`,
		userID, username, argonHash("LEGACY-RAW-KEY-0123456789", salt), salt); err != nil {
		t.Fatal(err)
	}
	if _, err := e.pool.Exec(t.Context(), `
		INSERT INTO account_keys (account_id, public_key) VALUES ($1, $2)`, userID, pub); err != nil {
		t.Fatal(err)
	}

	deviceID := newULID()
	issued := time.Now().UTC().Format(time.RFC3339)
	pubB64 := base64.StdEncoding.EncodeToString(pub)
	sig := ed25519.Sign(priv, DeviceCertMessage(userID, deviceID, pubB64, issued))
	var out loginResponse
	e.do(http.MethodPost, "/v1/auth/login", "", "", map[string]any{
		"username":     username,
		"recovery_key": "LEGACY-RAW-KEY-0123456789",
		"device": map[string]any{
			"device_id": deviceID, "public_key": pubB64,
			"certificate": base64.StdEncoding.EncodeToString(sig),
			"issued_at":   issued, "platform": "ios", "name": "Old iPhone",
		},
	}, http.StatusOK, &out)
	if out.User.ID != userID {
		t.Fatalf("logged in as %+v", out.User)
	}
	var emailVerified *time.Time
	if err := e.pool.QueryRow(t.Context(),
		`SELECT email_verified_at FROM users WHERE id = $1`, userID).Scan(&emailVerified); err != nil {
		t.Fatal(err)
	}
	if emailVerified != nil {
		t.Fatal("legacy account was silently marked email-verified")
	}
}

func TestMessageRateLimitAndViolation(t *testing.T) {
	e := newEnv(t)
	alice := e.registerWithEmail("rate_alice", "rate.alice@example.org")
	bob := e.register("rate_bob")
	a := e.login(alice, newULID(), "iPhone")
	b := e.login(bob, newULID(), "iPhone")
	var chat Chat
	e.do(http.MethodPost, "/v1/chats/direct", a.Token, a.ID,
		map[string]any{"peer_id": bob.UserID}, http.StatusOK, &chat)

	limit := e.srv.policy.LimitsFor("new").MessagesPerMinute
	for i := 0; i < limit; i++ {
		e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", a.Token, a.ID,
			map[string]any{"client_msg_id": uuid.NewString(), "type": "mls_application",
				"payload": map[string]any{"ciphertext_hex": "aa"}}, http.StatusCreated, nil)
	}
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", a.Token, a.ID,
		map[string]any{"client_msg_id": uuid.NewString(), "type": "mls_application",
			"payload": map[string]any{"ciphertext_hex": "aa"}}, http.StatusTooManyRequests, nil)

	var violations int
	if err := e.pool.QueryRow(t.Context(), `
		SELECT count(*) FROM security_events
		WHERE user_id = $1 AND kind = 'rate_limited_message'`, alice.UserID).Scan(&violations); err != nil {
		t.Fatal(err)
	}
	if violations == 0 {
		t.Fatal("rate limit was not recorded as a violation")
	}
	_ = b
}

func TestReportModerationAppeal(t *testing.T) {
	e := newEnv(t)
	alice := e.registerWithEmail("mod_alice", "mod.alice@example.org")
	bob := e.registerWithEmail("mod_bob", "mod.bob@example.org")
	a := e.login(alice, newULID(), "iPhone")
	b := e.login(bob, newULID(), "iPhone")
	var chat Chat
	e.do(http.MethodPost, "/v1/chats/direct", a.Token, a.ID,
		map[string]any{"peer_id": bob.UserID}, http.StatusOK, &chat)
	var sent struct {
		MessageID string `json:"message_id"`
	}
	e.do(http.MethodPost, "/v1/chats/"+chat.ID+"/messages", b.Token, b.ID,
		map[string]any{"client_msg_id": uuid.NewString(), "type": "mls_application",
			"payload": map[string]any{"ciphertext_hex": "bb"}}, http.StatusCreated, &sent)

	var report struct {
		ReportID string `json:"report_id"`
	}
	e.do(http.MethodPost, "/v1/reports", a.Token, a.ID,
		map[string]any{"message_id": sent.MessageID, "category": "spam", "note": "unsolicited"},
		http.StatusCreated, &report)

	var list []map[string]any
	e.admin(http.MethodGet, "/v1/admin/reports?status=open", nil, http.StatusOK, &list)
	if len(list) != 1 || list[0]["id"] != report.ReportID {
		t.Fatalf("reports = %+v", list)
	}
	e.admin(http.MethodPost, "/v1/admin/reports/"+report.ReportID+"/resolve",
		map[string]any{"status": "upheld", "note": "confirmed", "action": "restrict", "duration_hours": 24},
		http.StatusOK, nil)

	var restrictions map[string]any
	e.do(http.MethodGet, "/v1/me/restrictions", b.Token, b.ID, nil, http.StatusOK, &restrictions)
	if restrictions["level"] != "restricted" || restrictions["appealable"] != true {
		t.Fatalf("restrictions = %+v", restrictions)
	}
	action, ok := restrictions["action"].(map[string]any)
	if !ok || action["id"] == "" {
		t.Fatalf("no action in %+v", restrictions)
	}

	var appeal struct {
		AppealID string `json:"appeal_id"`
	}
	e.do(http.MethodPost, "/v1/appeals", b.Token, b.ID,
		map[string]any{"action_id": action["id"], "text": "this was a private conversation"},
		http.StatusCreated, &appeal)
	e.admin(http.MethodPost, "/v1/admin/appeals/"+appeal.AppealID+"/resolve",
		map[string]any{"status": "accepted", "resolution": "reviewed"}, http.StatusOK, nil)

	e.do(http.MethodGet, "/v1/me/restrictions", b.Token, b.ID, nil, http.StatusOK, &restrictions)
	if restrictions["level"] == "restricted" || restrictions["level"] == "blocked" {
		t.Fatalf("appeal did not lift the restriction: %+v", restrictions)
	}
}

func TestRegistrationRefusedWhenEmailIsNotConfigured(t *testing.T) {
	e := newEnv(t)
	old := e.srv.mailStatus
	e.srv.mailStatus = email.Status{Configured: false, Provider: "disabled"}
	t.Cleanup(func() { e.srv.mailStatus = old })
	status, body := e.postRaw("/v1/registrations", map[string]any{
		"email": "nope@example.org", "username": "nope_user", "display_name": "Nope",
	})
	if status != http.StatusServiceUnavailable || !strings.Contains(string(body), "email_unavailable") {
		t.Fatalf("status %d body %s", status, body)
	}
}
