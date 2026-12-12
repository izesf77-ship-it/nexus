package push

import (
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"os"
	"strings"
)

// JOSE primitives for APNs (ES256) and FCM service accounts (RS256).
//
// There is no third-party JWT dependency on purpose: the module already has no
// JWT library, and the two signing modes are a few lines each with the
// standard library. Fewer dependencies on the credential path is the point.

func b64url(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

// encodeJWTParts builds the three pieces of a compact JWT: the base64url
// header, the base64url claims and the signing input "header.claims".
func encodeJWTParts(header, claims map[string]any) (headerB64, claimsB64, signingInput string, err error) {
	h, err := json.Marshal(header)
	if err != nil {
		return "", "", "", fmt.Errorf("push: encode JWT header: %w", err)
	}
	c, err := json.Marshal(claims)
	if err != nil {
		return "", "", "", fmt.Errorf("push: encode JWT claims: %w", err)
	}
	headerB64 = b64url(h)
	claimsB64 = b64url(c)
	signingInput = headerB64 + "." + claimsB64
	return headerB64, claimsB64, signingInput, nil
}

// signES256 returns a compact JWT signed with ECDSA P-256 / SHA-256, the
// algorithm APNs requires. JOSE wants the raw R||S pair (32 bytes each), not
// the ASN.1 DER encoding produced by ecdsa.SignASN1.
func signES256(keyID string, claims map[string]any, key *ecdsa.PrivateKey) (string, error) {
	if key == nil {
		return "", errors.New("push: APNs signing key is nil")
	}
	if key.Curve != elliptic.P256() {
		return "", errors.New("push: APNs key is not an ECDSA P-256 key")
	}
	header := map[string]any{"alg": "ES256", "kid": keyID, "typ": "JWT"}
	_, _, signingInput, err := encodeJWTParts(header, claims)
	if err != nil {
		return "", err
	}
	digest := sha256.Sum256([]byte(signingInput))
	r, s, err := ecdsa.Sign(rand.Reader, key, digest[:])
	if err != nil {
		return "", fmt.Errorf("push: sign ES256: %w", err)
	}
	sig := make([]byte, 2*32)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	return signingInput + "." + b64url(sig), nil
}

// signRS256 returns a compact JWT signed with RSA PKCS#1 v1.5 / SHA-256, the
// algorithm Google service-account OAuth2 assertions use.
func signRS256(keyID string, claims map[string]any, key *rsa.PrivateKey) (string, error) {
	if key == nil {
		return "", errors.New("push: FCM signing key is nil")
	}
	header := map[string]any{"alg": "RS256", "typ": "JWT"}
	if keyID != "" {
		header["kid"] = keyID
	}
	_, _, signingInput, err := encodeJWTParts(header, claims)
	if err != nil {
		return "", err
	}
	digest := sha256.Sum256([]byte(signingInput))
	sig, err := rsa.SignPKCS1v15(rand.Reader, key, crypto.SHA256, digest[:])
	if err != nil {
		return "", fmt.Errorf("push: sign RS256: %w", err)
	}
	return signingInput + "." + b64url(sig), nil
}

// parseES256JWT verifies a JWT against an ECDSA P-256 public key. It exists
// for tests and for a future self-check; providers never accept tokens.
func parseES256JWT(token string, pub *ecdsa.PublicKey) (header, claims map[string]any, err error) {
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return nil, nil, errors.New("push: malformed JWT")
	}
	headerRaw, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return nil, nil, err
	}
	claimsRaw, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return nil, nil, err
	}
	sig, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		return nil, nil, err
	}
	if err := json.Unmarshal(headerRaw, &header); err != nil {
		return nil, nil, err
	}
	if err := json.Unmarshal(claimsRaw, &claims); err != nil {
		return nil, nil, err
	}
	if len(sig) != 64 {
		return nil, nil, errors.New("push: ES256 signature is not 64 bytes")
	}
	r := new(big.Int).SetBytes(sig[:32])
	s := new(big.Int).SetBytes(sig[32:])
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if !ecdsa.Verify(pub, digest[:], r, s) {
		return nil, nil, errors.New("push: ES256 signature does not verify")
	}
	return header, claims, nil
}

// loadECPrivateKey reads an APNs .p8 file. Apple issues PKCS#8, but SEC1 is
// accepted too so an operator who converted the key with openssl is not stuck.
func loadECPrivateKey(path string) (*ecdsa.PrivateKey, error) {
	if strings.TrimSpace(path) == "" {
		return nil, errors.New("push: APNs key path is empty")
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("push: read APNs key: %w", err)
	}
	block, _ := pem.Decode(raw)
	if block == nil {
		return nil, errors.New("push: APNs key is not PEM-encoded")
	}
	if parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes); err == nil {
		key, ok := parsed.(*ecdsa.PrivateKey)
		if !ok {
			return nil, errors.New("push: APNs .p8 file does not contain an ECDSA P-256 private key")
		}
		if key.Curve != elliptic.P256() {
			return nil, errors.New("push: APNs key must use the P-256 curve (ES256)")
		}
		return key, nil
	}
	key, err := x509.ParseECPrivateKey(block.Bytes)
	if err != nil {
		return nil, errors.New("push: APNs key is neither PKCS#8 nor SEC1")
	}
	if key.Curve != elliptic.P256() {
		return nil, errors.New("push: APNs key must use the P-256 curve (ES256)")
	}
	return key, nil
}

// loadRSAPrivateKey parses the private_key PEM block of a Google service
// account JSON.
func loadRSAPrivateKey(pemBytes []byte) (*rsa.PrivateKey, error) {
	block, _ := pem.Decode(pemBytes)
	if block == nil {
		return nil, errors.New("push: service account private_key is not PEM-encoded")
	}
	if parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes); err == nil {
		key, ok := parsed.(*rsa.PrivateKey)
		if !ok {
			return nil, errors.New("push: service account private_key is not an RSA key")
		}
		return key, nil
	}
	if key, err := x509.ParsePKCS1PrivateKey(block.Bytes); err == nil {
		return key, nil
	}
	return nil, errors.New("push: service account private_key is neither PKCS#8 nor PKCS#1")
}
