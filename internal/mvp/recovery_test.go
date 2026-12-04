package mvp

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base32"
	"encoding/base64"
	"net/http"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/chacha20poly1305"
	"golang.org/x/crypto/hkdf"
)

// The test client mirrors what the iOS client does, byte for byte: the escrow is
// produced here, uploaded, fetched back and opened here. If the two ever drift,
// these tests keep passing while the product is broken — so the constants below
// are duplicated in ios/Nexus/Crypto/RecoveryCrypto.swift on purpose, and
// TestEscrowInteropVector pins them.

const (
	testAuthInfo   = "nexus.auth.v1"
	testEscrowInfo = "nexus.escrow.v1"
	testAuthSalt   = "nexus-recovery-auth-v1|"
	testEscrowAAD  = "nexus-escrow-v1|"
)

var base32NoPad = base32.StdEncoding.WithPadding(base32.NoPadding)

// testRecoveryKey returns a 32-character key, the same shape the client shows.
func testRecoveryKey(t *testing.T) (string, []byte) {
	t.Helper()
	raw := make([]byte, 20)
	if _, err := rand.Read(raw); err != nil {
		t.Fatal(err)
	}
	return base32NoPad.EncodeToString(raw), raw
}

func deriveKey(ikm, salt []byte, info string) []byte {
	out := make([]byte, 32)
	r := hkdf.New(sha256.New, ikm, salt, []byte(info))
	if _, err := r.Read(out); err != nil {
		panic(err)
	}
	return out
}

func testAuthSecret(keyRaw []byte, username string) []byte {
	return deriveKey(keyRaw, []byte(testAuthSalt+username), testAuthInfo)
}

func testSealEscrow(t *testing.T, seed []byte, username string, keyRaw []byte) escrowPayload {
	t.Helper()
	salt := make([]byte, 32)
	nonce := make([]byte, chacha20poly1305.NonceSize)
	if _, err := rand.Read(salt); err != nil {
		t.Fatal(err)
	}
	if _, err := rand.Read(nonce); err != nil {
		t.Fatal(err)
	}
	pub := ed25519.NewKeyFromSeed(seed).Public().(ed25519.PublicKey)
	sum := sha256.Sum256(pub)
	plain := make([]byte, 0, 66)
	plain = append(plain, escrowVersion, 1)
	plain = append(plain, seed...)
	plain = append(plain, sum[:]...)

	aead, err := chacha20poly1305.New(deriveKey(keyRaw, salt, testEscrowInfo))
	if err != nil {
		t.Fatal(err)
	}
	sealed := aead.Seal(nil, nonce, plain, []byte(testEscrowAAD+username))
	return escrowPayload{
		Version:     escrowVersion,
		KDF:         escrowKDF,
		KDFSalt:     base64.StdEncoding.EncodeToString(salt),
		Cipher:      escrowCipher,
		Nonce:       base64.StdEncoding.EncodeToString(nonce),
		Ciphertext:  base64.StdEncoding.EncodeToString(sealed),
		Fingerprint: base64.StdEncoding.EncodeToString(sum[:]),
	}
}

func testOpenEscrow(t *testing.T, p escrowPayload, username string, keyRaw []byte) []byte {
	t.Helper()
	salt, _ := base64.StdEncoding.DecodeString(p.KDFSalt)
	nonce, _ := base64.StdEncoding.DecodeString(p.Nonce)
	sealed, _ := base64.StdEncoding.DecodeString(p.Ciphertext)
	aead, err := chacha20poly1305.New(deriveKey(keyRaw, salt, testEscrowInfo))
	if err != nil {
		t.Fatal(err)
	}
	plain, err := aead.Open(nil, nonce, sealed, []byte(testEscrowAAD+username))
	if err != nil {
		t.Fatalf("escrow did not open: %v", err)
	}
	if len(plain) != 66 {
		t.Fatalf("escrow plaintext is %d bytes, want 66", len(plain))
	}
	return plain[2:34]
}

// --- tests -----------------------------------------------------------------

// TestRecoveryEscrowRoundTrip is the contract the whole feature rests on: the
// blob comes back byte-identical, opens with the key, and does not open with a
// key that is one character off.
func TestRecoveryEscrowRoundTrip(t *testing.T) {
	e := newEnv(t)
	acc := e.register("escrow_roundtrip")

	var out fetchEscrowResponse
	e.do(http.MethodPost, "/v1/recovery/fetch", "", "", map[string]any{
		"username":    acc.Username,
		"auth_secret": base64.StdEncoding.EncodeToString(acc.AuthSecret),
	}, http.StatusOK, &out)

	if out.AccountID != acc.UserID {
		t.Fatalf("account id %q, want %q", out.AccountID, acc.UserID)
	}
	if out.Ticket == "" || out.ExpiresIn <= 0 {
		t.Fatalf("ticket missing: %+v", out)
	}
	seed := testOpenEscrow(t, out.Escrow, acc.Username, acc.KeyRaw)
	if string(seed) != string(acc.Key.Seed()) {
		t.Fatal("recovered seed does not match the account key")
	}

	// A single wrong byte must fail, not fall back to anything.
	other := make([]byte, len(acc.KeyRaw))
	copy(other, acc.KeyRaw)
	other[0] ^= 0x01
	e.do(http.MethodPost, "/v1/recovery/fetch", "", "", map[string]any{
		"username":    acc.Username,
		"auth_secret": base64.StdEncoding.EncodeToString(testAuthSecret(other, acc.Username)),
	}, http.StatusUnauthorized, nil)
}

// TestRecoveryRestoresAccountOnNewDevice walks the actual failure the product
// had: a second device holds no private key, fetches the escrow, and signs its
// own certificate with the recovered key.
func TestRecoveryRestoresAccountOnNewDevice(t *testing.T) {
	e := newEnv(t)
	acc := e.register("second_device")

	var fetched fetchEscrowResponse
	e.do(http.MethodPost, "/v1/recovery/fetch", "", "", map[string]any{
		"username":    acc.Username,
		"auth_secret": base64.StdEncoding.EncodeToString(acc.AuthSecret),
	}, http.StatusOK, &fetched)

	seed := testOpenEscrow(t, fetched.Escrow, acc.Username, acc.KeyRaw)
	recovered := ed25519.NewKeyFromSeed(seed)

	devicePub, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	deviceID := newULID()
	issued := time.Now().UTC().Format(time.RFC3339)
	pubB64 := base64.StdEncoding.EncodeToString(devicePub)
	sig := ed25519.Sign(recovered, DeviceCertMessage(acc.UserID, deviceID, pubB64, issued))

	var login loginResponse
	e.do(http.MethodPost, "/v1/auth/login", "", "", map[string]any{
		"username":        acc.Username,
		"recovery_ticket": fetched.Ticket,
		"device": map[string]any{
			"device_id":   deviceID,
			"public_key":  pubB64,
			"certificate": base64.StdEncoding.EncodeToString(sig),
			"issued_at":   issued,
			"platform":    "ios",
			"name":        "Recovered iPhone",
		},
	}, http.StatusOK, &login)
	if login.User.ID != acc.UserID {
		t.Fatalf("logged into %q, want %q", login.User.ID, acc.UserID)
	}
	if login.Tokens.AccessToken == "" {
		t.Fatal("no access token issued")
	}

	// The ticket was the receipt for exactly one login.
	e.do(http.MethodPost, "/v1/auth/login", "", "", map[string]any{
		"username":        acc.Username,
		"recovery_ticket": fetched.Ticket,
		"device": map[string]any{
			"device_id":   deviceID,
			"public_key":  pubB64,
			"certificate": base64.StdEncoding.EncodeToString(sig),
			"issued_at":   issued,
			"platform":    "ios",
			"name":        "Recovered iPhone",
		},
	}, http.StatusUnauthorized, nil)
}

// TestLoginWithAuthSecret covers the same-device path, where the key is already
// in the Keychain and no escrow fetch is needed.
func TestLoginWithAuthSecret(t *testing.T) {
	e := newEnv(t)
	acc := e.register("secret_login")

	devicePub, devicePriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	deviceID := newULID()
	issued := time.Now().UTC().Format(time.RFC3339)
	pubB64 := base64.StdEncoding.EncodeToString(devicePub)
	sig := ed25519.Sign(acc.Key, DeviceCertMessage(acc.UserID, deviceID, pubB64, issued))

	var out loginResponse
	e.do(http.MethodPost, "/v1/auth/login", "", "", map[string]any{
		"username":    acc.Username,
		"auth_secret": base64.StdEncoding.EncodeToString(acc.AuthSecret),
		"device": map[string]any{
			"device_id":   deviceID,
			"public_key":  pubB64,
			"certificate": base64.StdEncoding.EncodeToString(sig),
			"issued_at":   issued,
			"platform":    "ios",
			"name":        "iPhone",
		},
	}, http.StatusOK, &out)
	_ = devicePriv
	if out.Tokens.RefreshToken == "" {
		t.Fatal("no refresh token")
	}
}

// TestLegacyAccountKeepsRawKeyLogin guards the deployed alpha: accounts created
// before the escrow have a hash of the key itself and no blob.
func TestLegacyAccountKeepsRawKeyLogin(t *testing.T) {
	e := newEnv(t)
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	key, _ := testRecoveryKey(t)
	salt := randomBytes(16)
	userID := newULID()
	if _, err := e.pool.Exec(t.Context(), `
		INSERT INTO users (id, username, display_name, recovery_hash, recovery_salt, status)
		VALUES ($1, 'legacy_user', 'Legacy', $2, $3, 'active')`,
		userID, argonHash(key, salt), salt); err != nil {
		t.Fatal(err)
	}
	if _, err := e.pool.Exec(t.Context(), `INSERT INTO account_keys (account_id, public_key) VALUES ($1, $2)`,
		userID, pub); err != nil {
		t.Fatal(err)
	}

	devicePub, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	deviceID := newULID()
	issued := time.Now().UTC().Format(time.RFC3339)
	pubB64 := base64.StdEncoding.EncodeToString(devicePub)
	sig := ed25519.Sign(priv, DeviceCertMessage(userID, deviceID, pubB64, issued))

	var out loginResponse
	e.do(http.MethodPost, "/v1/auth/login", "", "", map[string]any{
		"username":     "legacy_user",
		"recovery_key": key,
		"device": map[string]any{
			"device_id":   deviceID,
			"public_key":  pubB64,
			"certificate": base64.StdEncoding.EncodeToString(sig),
			"issued_at":   issued,
			"platform":    "ios",
			"name":        "Old iPhone",
		},
	}, http.StatusOK, &out)

	// The same account must not hand out an escrow it never had.
	e.do(http.MethodPost, "/v1/recovery/fetch", "", "", map[string]any{
		"username":    "legacy_user",
		"auth_secret": base64.StdEncoding.EncodeToString(testAuthSecret([]byte(key), "legacy_user")),
	}, http.StatusUnauthorized, nil)
}

// TestRotateRecoveryReplacesKey checks that rotation needs the current key and
// that the old one stops working afterwards.
func TestRotateRecoveryReplacesKey(t *testing.T) {
	e := newEnv(t)
	acc := e.register("rotate_user")
	dev := e.login(acc, newULID(), "iPhone")

	newKey, newRaw := testRecoveryKey(t)
	newSecret := testAuthSecret(newRaw, acc.Username)
	escrow := testSealEscrow(t, acc.Key.Seed(), acc.Username, newRaw)

	// Without the current key the rotation is refused.
	e.do(http.MethodPost, "/v1/recovery/rotate", dev.Token, dev.ID, map[string]any{
		"current_auth_secret": base64.StdEncoding.EncodeToString([]byte("wrong")),
		"auth_secret":         base64.StdEncoding.EncodeToString(newSecret),
		"escrow":              escrow,
	}, http.StatusForbidden, nil)

	e.do(http.MethodPost, "/v1/recovery/rotate", dev.Token, dev.ID, map[string]any{
		"current_auth_secret": base64.StdEncoding.EncodeToString(acc.AuthSecret),
		"auth_secret":         base64.StdEncoding.EncodeToString(newSecret),
		"escrow":              escrow,
	}, http.StatusOK, nil)

	// Old secret is dead.
	e.do(http.MethodPost, "/v1/recovery/fetch", "", "", map[string]any{
		"username":    acc.Username,
		"auth_secret": base64.StdEncoding.EncodeToString(acc.AuthSecret),
	}, http.StatusUnauthorized, nil)

	// New secret opens the new blob, and the blob still carries the same account
	// key — rotation changes the wrapper, never the identity.
	var out fetchEscrowResponse
	e.do(http.MethodPost, "/v1/recovery/fetch", "", "", map[string]any{
		"username":    acc.Username,
		"auth_secret": base64.StdEncoding.EncodeToString(newSecret),
	}, http.StatusOK, &out)
	if string(testOpenEscrow(t, out.Escrow, acc.Username, newRaw)) != string(acc.Key.Seed()) {
		t.Fatal("rotated escrow does not hold the account key")
	}
	_ = newKey

	var status map[string]any
	e.do(http.MethodGet, "/v1/recovery/status", dev.Token, dev.ID, nil, http.StatusOK, &status)
	if status["has_escrow"] != true || status["scheme"] != recoverySchemeHKDF {
		t.Fatalf("unexpected status: %+v", status)
	}
}

// TestRegisterRequiresEscrow makes the failure mode impossible: no account
// without a sealed key, and no blob that seals a different key.
func TestRegisterRequiresEscrow(t *testing.T) {
	e := newEnv(t)
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	base := map[string]any{
		"email":              "no_escrow@example.org",
		"username":           "no_escrow_user",
		"display_name":       "No Escrow",
		"account_public_key": base64.StdEncoding.EncodeToString(pub),
		"device": map[string]any{
			"device_id": newULID(),
			"platform":  "ios",
			"name":      "Test iPhone",
		},
	}
	e.do(http.MethodPost, "/v1/registrations", "", "", base, http.StatusBadRequest, nil)

	key, raw := testRecoveryKey(t)
	escrow := testSealEscrow(t, priv.Seed(), "no_escrow_user", raw)
	escrow.Fingerprint = base64.StdEncoding.EncodeToString(make([]byte, 32))

	withBadFingerprint := map[string]any{}
	for k, v := range base {
		withBadFingerprint[k] = v
	}
	withBadFingerprint["recovery"] = map[string]any{
		"scheme":      recoverySchemeHKDF,
		"auth_secret": base64.StdEncoding.EncodeToString(testAuthSecret(raw, "no_escrow_user")),
		"escrow":      escrow,
	}
	e.do(http.MethodPost, "/v1/registrations", "", "", withBadFingerprint, http.StatusBadRequest, nil)
	_ = key
}

// TestEscrowIsStoredSealed reads the row straight from the database: the account
// seed must not appear anywhere in it.
func TestEscrowIsStoredSealed(t *testing.T) {
	e := newEnv(t)
	acc := e.register("sealed_at_rest")

	var ciphertext, salt []byte
	if err := e.pool.QueryRow(t.Context(),
		`SELECT ciphertext, kdf_salt FROM recovery_escrows WHERE account_id = $1`, acc.UserID).
		Scan(&ciphertext, &salt); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(ciphertext), string(acc.Key.Seed())) {
		t.Fatal("account seed is stored in the clear")
	}
	if strings.Contains(string(salt), string(acc.Key.Seed())) {
		t.Fatal("account seed leaked into the salt")
	}
	if len(ciphertext) < 48 {
		t.Fatalf("ciphertext is %d bytes", len(ciphertext))
	}
}
