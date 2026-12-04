package attestation

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"crypto/x509"
	"encoding/asn1"
	"encoding/base64"
	"encoding/binary"
	"fmt"
	"os"
	"time"

	"github.com/fxamacker/cbor/v2"
)

// AppleConfig is what the server needs to verify an App Attest attestation.
// Apple does not run a verification service: the statement is checked locally
// against Apple's certificate chain, so the roots have to be supplied.
type AppleConfig struct {
	BundleID string
	TeamID   string
	// RootsPEM is a path to Apple's root certificate(s), normally
	// "Apple Root CA - G3". Supplying it is an explicit act: without it the
	// verifier is unavailable rather than trusting anything.
	RootsPEM string
}

type Apple struct {
	bundleID string
	teamID   string
	roots    *x509.CertPool
}

func NewApple(cfg AppleConfig) (*Apple, error) {
	if cfg.BundleID == "" || cfg.TeamID == "" {
		return nil, fmt.Errorf("attestation: NEXUS_APPATTEST_BUNDLE_ID and NEXUS_APPATTEST_TEAM_ID are required")
	}
	raw, err := os.ReadFile(cfg.RootsPEM)
	if err != nil {
		return nil, fmt.Errorf("attestation: Apple roots: %w", err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(raw) {
		return nil, fmt.Errorf("attestation: Apple roots file contains no certificates")
	}
	return &Apple{bundleID: cfg.BundleID, teamID: cfg.TeamID, roots: pool}, nil
}

func (a *Apple) Available(string) bool { return a != nil && a.roots != nil }

// appleAttestationExtension is OID 1.2.840.113635.100.8.2. The nonce sits in a
// context-specific [1] wrapper inside a sequence.
var appleAttestationExtension = asn1.ObjectIdentifier{1, 2, 840, 113635, 100, 8, 2}

type appleNonceExtension struct {
	Nonce []byte `asn1:"tag:1,explicit"`
}

type coseKey struct {
	Kty int    `cbor:"1,keyasint"`
	Alg int    `cbor:"3,keyasint"`
	Crv int    `cbor:"-1,keyasint"`
	X   []byte `cbor:"-2,keyasint"`
	Y   []byte `cbor:"-3,keyasint"`
}

type attestationObject struct {
	Fmt     string `cbor:"fmt"`
	AttStmt struct {
		X5C     [][]byte `cbor:"x5c"`
		Receipt []byte   `cbor:"receipt"`
	} `cbor:"attStmt"`
	AuthData []byte `cbor:"authData"`
}

// Verify checks an App Attest attestation:
//
//   - the CBOR envelope is the Apple format;
//   - rpIdHash is SHA-256 of "<teamID>.<bundleID>";
//   - the nonce in the credential certificate is SHA-256(authData ||
//     SHA-256(challenge));
//   - the certificate chain terminates in the configured Apple roots;
//   - the certificate's public key is the COSE key in authData.
//
// This is the algorithm Apple documents. It does not check the receipt: the
// receipt is Apple's risk metric, not a proof of integrity, and validating it
// requires a call to Apple that is out of scope here.
func (a *Apple) Verify(_ context.Context, req Request) (Result, error) {
	res := Result{Platform: "ios"}
	if !a.Available("ios") {
		res.Reason = "not_configured"
		return res, nil
	}
	if req.Token == "" || req.Challenge == "" {
		return res, fmt.Errorf("attestation: token and challenge are required")
	}
	raw, err := base64.StdEncoding.DecodeString(req.Token)
	if err != nil {
		if raw, err = base64.RawURLEncoding.DecodeString(req.Token); err != nil {
			return res, fmt.Errorf("attestation: token is not base64")
		}
	}
	challenge, err := base64.StdEncoding.DecodeString(req.Challenge)
	if err != nil {
		if challenge, err = base64.RawURLEncoding.DecodeString(req.Challenge); err != nil {
			return res, fmt.Errorf("attestation: challenge is not base64")
		}
	}

	var obj attestationObject
	mode, err := cbor.DecOptions{MaxArrayElements: 16, MaxMapPairs: 16, MaxNestedLevels: 8}.DecMode()
	if err != nil {
		return res, fmt.Errorf("attestation: cbor mode")
	}
	if err := mode.NewDecoder(bytes.NewReader(raw)).Decode(&obj); err != nil {
		return res, fmt.Errorf("attestation: cannot decode Apple attestation")
	}
	if obj.Fmt != "apple-appattest" {
		res.Reason = "wrong_format"
		return res, nil
	}
	if len(obj.AttStmt.X5C) < 2 {
		res.Reason = "missing_certificates"
		return res, nil
	}
	if len(obj.AuthData) < 55 {
		res.Reason = "short_auth_data"
		return res, nil
	}

	wantRP := sha256.Sum256([]byte(a.teamID + "." + a.bundleID))
	if !bytes.Equal(obj.AuthData[:32], wantRP[:]) {
		res.Reason = "wrong_relying_party"
		return res, nil
	}

	credLen := int(binary.BigEndian.Uint16(obj.AuthData[53:55]))
	if credLen <= 0 || 55+credLen > len(obj.AuthData) {
		res.Reason = "bad_credential_id"
		return res, nil
	}
	coseRaw := obj.AuthData[55+credLen:]
	var key coseKey
	if err := cbor.Unmarshal(coseRaw, &key); err != nil {
		res.Reason = "bad_public_key"
		return res, nil
	}
	if key.Kty != 2 || key.Crv != 1 || len(key.X) != 32 || len(key.Y) != 32 {
		res.Reason = "unsupported_public_key"
		return res, nil
	}

	certs := make([]*x509.Certificate, 0, len(obj.AttStmt.X5C))
	for _, der := range obj.AttStmt.X5C {
		cert, err := x509.ParseCertificate(der)
		if err != nil {
			res.Reason = "bad_certificate"
			return res, nil
		}
		certs = append(certs, cert)
	}
	leaf := certs[0]
	intermediates := x509.NewCertPool()
	for _, c := range certs[1:] {
		intermediates.AddCert(c)
	}
	if _, err := leaf.Verify(x509.VerifyOptions{
		Roots: a.roots, Intermediates: intermediates,
		KeyUsages: []x509.ExtKeyUsage{x509.ExtKeyUsageAny},
	}); err != nil {
		res.Reason = "untrusted_chain"
		return res, nil
	}

	var nonce []byte
	for _, ext := range leaf.Extensions {
		if ext.Id.Equal(appleAttestationExtension) {
			var parsed appleNonceExtension
			if _, err := asn1.Unmarshal(ext.Value, &parsed); err != nil {
				res.Reason = "bad_nonce_extension"
				return res, nil
			}
			nonce = parsed.Nonce
		}
	}
	if len(nonce) != 32 {
		res.Reason = "missing_nonce"
		return res, nil
	}
	clientHash := sha256.Sum256(challenge)
	nonceInput := append(append([]byte{}, obj.AuthData...), clientHash[:]...)
	wantNonce := sha256.Sum256(nonceInput)
	if !bytes.Equal(nonce, wantNonce[:]) {
		res.Reason = "nonce_mismatch"
		return res, nil
	}

	pub, ok := leaf.PublicKey.(*ecdsa.PublicKey)
	if !ok || pub.Curve != elliptic.P256() ||
		!bytes.Equal(pub.X.FillBytes(make([]byte, 32)), key.X) ||
		!bytes.Equal(pub.Y.FillBytes(make([]byte, 32)), key.Y) {
		res.Reason = "key_mismatch"
		return res, nil
	}

	res.Verified = true
	res.Reason = "verified"
	return res, nil
}

// ChallengeTTL bounds how long an attestation challenge may be used. Apple's
// clientDataHash is not time-bound on its own, so the server keeps the clock.
const ChallengeTTL = 5 * time.Minute

// EncodeChallenge is used by tests and clients that need the canonical form.
func EncodeChallenge(raw []byte) string { return base64.StdEncoding.EncodeToString(raw) }
