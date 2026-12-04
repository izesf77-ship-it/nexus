package attestation

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"encoding/base64"
	"encoding/binary"
	"encoding/pem"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/fxamacker/cbor/v2"
)

func TestPlayIntegrityVerdicts(t *testing.T) {
	good := `{"tokenPayloadExternal":{
		"requestDetails":{"requestPackageName":"com.nexus.app"},
		"appIntegrity":{"appRecognitionVerdict":"PLAY_RECOGNIZED","packageName":"com.nexus.app","certificateSha256Digest":["abc"]},
		"deviceIntegrity":{"deviceRecognitionVerdict":["MEETS_DEVICE_INTEGRITY"]}}}`
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer test-token" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		if r.URL.Path != "/com.nexus.app:decodeIntegrityToken" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte(good))
	}))
	defer srv.Close()

	v := NewPlay(PlayConfig{
		PackageName:    "com.nexus.app",
		Endpoint:       srv.URL,
		AllowedDigests: []string{"abc"},
		TokenSource:    staticToken("test-token"),
		HTTPClient:     srv.Client(),
	})
	res, err := v.Verify(context.Background(), Request{Platform: "android", Token: "token"})
	if err != nil || !res.Verified {
		t.Fatalf("valid verdict rejected: %+v %v", res, err)
	}

	bad := `{"tokenPayloadExternal":{
		"appIntegrity":{"appRecognitionVerdict":"UNRECOGNIZED_VERSION","packageName":"com.nexus.app"},
		"deviceIntegrity":{"deviceRecognitionVerdict":["MEETS_DEVICE_INTEGRITY"]}}}`
	srv.Config.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(bad))
	})
	res, err = v.Verify(context.Background(), Request{Platform: "android", Token: "token"})
	if err != nil || res.Verified || res.Reason != "app_not_recognized" {
		t.Fatalf("bad verdict accepted: %+v %v", res, err)
	}
}

func TestNoneIsNeverVerified(t *testing.T) {
	res, err := None{}.Verify(context.Background(), Request{Platform: "ios", Token: "x"})
	if err != nil {
		t.Fatal(err)
	}
	if res.Verified {
		t.Fatal("None verified something")
	}
	if (Set{}).Available("ios") {
		t.Fatal("empty set claims availability")
	}
}

// --- App Attest ------------------------------------------------------------

// buildAppleFixture creates a complete, verifiable statement. It is separate
// from testChain because the leaf must be signed by the intermediate key,
// which has to stay in scope.
func buildAppleFixture(t *testing.T, teamID, bundleID string) (rootPEM, token, challenge string) {
	t.Helper()
	now := time.Now()
	rootKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	rootTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(11), Subject: pkix.Name{CommonName: "Root"},
		NotBefore: now.Add(-time.Hour), NotAfter: now.Add(24 * time.Hour),
		IsCA: true, BasicConstraintsValid: true, MaxPathLen: 2,
		KeyUsage: x509.KeyUsageCertSign | x509.KeyUsageDigitalSignature,
	}
	rootDER, err := x509.CreateCertificate(rand.Reader, rootTmpl, rootTmpl, &rootKey.PublicKey, rootKey)
	if err != nil {
		t.Fatal(err)
	}
	rootCert, _ := x509.ParseCertificate(rootDER)

	interKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	interTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(12), Subject: pkix.Name{CommonName: "Intermediate"},
		NotBefore: now.Add(-time.Hour), NotAfter: now.Add(24 * time.Hour),
		IsCA: true, BasicConstraintsValid: true, MaxPathLen: 0,
		KeyUsage: x509.KeyUsageCertSign | x509.KeyUsageDigitalSignature,
	}
	interDER, err := x509.CreateCertificate(rand.Reader, interTmpl, rootCert, &interKey.PublicKey, rootKey)
	if err != nil {
		t.Fatal(err)
	}
	interCert, _ := x509.ParseCertificate(interDER)

	leafKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	credID := make([]byte, 32)
	_, _ = rand.Read(credID)
	cose, _ := cbor.Marshal(coseKey{
		Kty: 2, Alg: -7, Crv: 1,
		X: leafKey.PublicKey.X.FillBytes(make([]byte, 32)),
		Y: leafKey.PublicKey.Y.FillBytes(make([]byte, 32)),
	})
	rp := sha256.Sum256([]byte(teamID + "." + bundleID))
	var auth bytes.Buffer
	auth.Write(rp[:])
	auth.WriteByte(0x41)
	_ = binary.Write(&auth, binary.BigEndian, uint32(0))
	auth.Write(make([]byte, 16))
	_ = binary.Write(&auth, binary.BigEndian, uint16(len(credID)))
	auth.Write(credID)
	auth.Write(cose)
	authData := auth.Bytes()

	challengeBytes := make([]byte, 32)
	_, _ = rand.Read(challengeBytes)
	clientHash := sha256.Sum256(challengeBytes)
	nonceInput := append(append([]byte{}, authData...), clientHash[:]...)
	nonce := sha256.Sum256(nonceInput)
	ext, err := asn1.Marshal(appleNonceExtension{Nonce: nonce[:]})
	if err != nil {
		t.Fatal(err)
	}
	leafTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(13), Subject: pkix.Name{CommonName: "Credential"},
		NotBefore: now.Add(-time.Hour), NotAfter: now.Add(24 * time.Hour),
		KeyUsage:        x509.KeyUsageDigitalSignature,
		ExtraExtensions: []pkix.Extension{{Id: appleAttestationExtension, Value: ext}},
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafTmpl, interCert, &leafKey.PublicKey, interKey)
	if err != nil {
		t.Fatal(err)
	}

	obj := attestationObject{Fmt: "apple-appattest", AuthData: authData}
	obj.AttStmt.X5C = [][]byte{leafDER, interDER}
	raw, err := cbor.Marshal(obj)
	if err != nil {
		t.Fatal(err)
	}
	return string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: rootDER})),
		base64.StdEncoding.EncodeToString(raw),
		base64.StdEncoding.EncodeToString(challengeBytes)
}

func TestAppleAppAttestVerification(t *testing.T) {
	rootPEM, token, challenge := buildAppleFixture(t, "TEAM123", "com.nexus.app")
	dir := t.TempDir()
	roots := filepath.Join(dir, "roots.pem")
	if err := os.WriteFile(roots, []byte(rootPEM), 0o600); err != nil {
		t.Fatal(err)
	}
	v, err := NewApple(AppleConfig{BundleID: "com.nexus.app", TeamID: "TEAM123", RootsPEM: roots})
	if err != nil {
		t.Fatal(err)
	}
	res, err := v.Verify(context.Background(), Request{
		Platform: "ios", Token: token, Challenge: challenge,
	})
	if err != nil {
		t.Fatal(err)
	}
	if !res.Verified {
		t.Fatalf("valid attestation rejected: %+v", res)
	}

	// A different challenge must not open the same statement.
	other := base64.StdEncoding.EncodeToString([]byte("another challenge"))
	res, err = v.Verify(context.Background(), Request{Platform: "ios", Token: token, Challenge: other})
	if err != nil {
		t.Fatal(err)
	}
	if res.Verified || res.Reason != "nonce_mismatch" {
		t.Fatalf("nonce was not bound: %+v", res)
	}

	// The relying party id is the app identity; another bundle id must fail.
	otherApp, err := NewApple(AppleConfig{BundleID: "com.evil.app", TeamID: "TEAM123", RootsPEM: roots})
	if err != nil {
		t.Fatal(err)
	}
	res, err = otherApp.Verify(context.Background(), Request{Platform: "ios", Token: token, Challenge: challenge})
	if err != nil {
		t.Fatal(err)
	}
	if res.Verified || res.Reason != "wrong_relying_party" {
		t.Fatalf("rpId not checked: %+v", res)
	}
}

func TestAppleRejectsWrongFormat(t *testing.T) {
	rootPEM, _, _ := buildAppleFixture(t, "TEAM123", "com.nexus.app")
	dir := t.TempDir()
	roots := filepath.Join(dir, "roots.pem")
	_ = os.WriteFile(roots, []byte(rootPEM), 0o600)
	v, _ := NewApple(AppleConfig{BundleID: "com.nexus.app", TeamID: "TEAM123", RootsPEM: roots})

	raw, _ := cbor.Marshal(map[string]string{"fmt": "android-key"})
	res, err := v.Verify(context.Background(), Request{
		Platform: "ios", Token: base64.StdEncoding.EncodeToString(raw),
		Challenge: base64.StdEncoding.EncodeToString([]byte("x")),
	})
	if err != nil {
		t.Fatal(err)
	}
	if res.Verified || res.Reason != "wrong_format" {
		t.Fatalf("wrong format accepted: %+v", res)
	}
}
