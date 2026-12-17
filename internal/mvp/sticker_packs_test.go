package mvp

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"strconv"
	"testing"

	"github.com/nexusgram/nexus/internal/poc/delivery"
)

const testPackID = "7f3d2c1a-9b8e-4f6a-8c5d-1e2f3a4b5c6d"

func randomToken(t *testing.T) string {
	t.Helper()
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		t.Fatal(err)
	}
	return base64.RawURLEncoding.EncodeToString(raw)
}

func tokenHashB64(token string) string {
	sum := sha256.Sum256([]byte(token))
	return base64.StdEncoding.EncodeToString(sum[:])
}

// packRequest performs a sticker-pack request with arbitrary headers/body so
// binary bundles and capability tokens can be exercised the same way a client
// does. It never fails the test on an unexpected status; the caller asserts.
func (e *env) packRequest(method, path, token, deviceID string,
	body []byte, headers map[string]string) (int, []byte, http.Header) {
	e.t.Helper()
	req, err := http.NewRequest(method, e.http.URL+path, bytes.NewReader(body))
	if err != nil {
		e.t.Fatal(err)
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	if deviceID != "" {
		req.Header.Set("X-Device-Id", deviceID)
	}
	for key, value := range headers {
		req.Header.Set(key, value)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatalf("%s %s: %v", method, path, err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, raw, resp.Header
}

type packUploadResponse struct {
	PackID       string `json:"pack_id"`
	Revision     int    `json:"revision"`
	BundleSize   int    `json:"bundle_size"`
	BundleSHA256 string `json:"bundle_sha256"`
}

func packHeaders(token string, keyWrap []byte, expectedRevision int) map[string]string {
	headers := map[string]string{
		"Content-Type":            "application/octet-stream",
		"X-Nexus-Pack-Token-Hash": tokenHashB64(token),
		"X-Nexus-Pack-Key-Wrap":   base64.StdEncoding.EncodeToString(keyWrap),
	}
	if expectedRevision > 0 {
		headers["X-Nexus-Pack-Expected-Revision"] = strconv.Itoa(expectedRevision)
	}
	return headers
}

func TestStickerPackSyncLifecycle(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alicepack")
	bob := e.register("bobpack")
	carol := e.register("carolpack")
	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	a2 := e.login(alice, delivery.NewULID(), "Alice iPad")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")
	b2 := e.login(bob, delivery.NewULID(), "Bob Pixel")
	c1 := e.login(carol, delivery.NewULID(), "Carol iPhone")

	token := randomToken(t)
	ownerWrap := bytes.Repeat([]byte{0x11}, 60)
	firstBundle := make([]byte, 4096)
	for i := range firstBundle {
		firstBundle[i] = byte(i * 7)
	}
	firstSum := sha256.Sum256(firstBundle)

	// Publish: create at revision 1. The server sees only ciphertext.
	status, raw, _ := e.packRequest(http.MethodPut, "/v1/sticker-packs/"+testPackID+"/bundle",
		a1.Token, a1.ID, firstBundle, packHeaders(token, ownerWrap, 0))
	if status != http.StatusCreated {
		t.Fatalf("publish: status %d: %s", status, raw)
	}
	var created packUploadResponse
	if err := json.Unmarshal(raw, &created); err != nil {
		t.Fatal(err)
	}
	if created.Revision != 1 || created.BundleSize != len(firstBundle) {
		t.Fatalf("publish response: %+v", created)
	}
	if created.BundleSHA256 != base64.StdEncoding.EncodeToString(firstSum[:]) {
		t.Fatalf("publish sha256 mismatch: %s", created.BundleSHA256)
	}

	// The owner's collection contains the pack, with the sealed key kept
	// verbatim. This is what the second device of the same account reads.
	var saved stickerPackSavedList
	e.do(http.MethodGet, "/v1/sticker-packs/saved", a1.Token, a1.ID, nil, http.StatusOK, &saved)
	if len(saved.Packs) != 1 {
		t.Fatalf("owner saved packs: %d", len(saved.Packs))
	}
	ownerView := saved.Packs[0]
	if ownerView.PackID != testPackID || ownerView.Role != "owner" || !ownerView.Available || ownerView.Revision != 1 {
		t.Fatalf("owner view: %+v", ownerView)
	}
	if ownerView.KeyWrap != base64.StdEncoding.EncodeToString(ownerWrap) {
		t.Fatalf("owner key wrap not preserved")
	}

	// The owner's second device (no local pack yet) can list and fetch.
	e.do(http.MethodGet, "/v1/sticker-packs/saved", a2.Token, a2.ID, nil, http.StatusOK, &saved)
	if len(saved.Packs) != 1 || saved.Packs[0].Role != "owner" {
		t.Fatalf("second device owner view: %+v", saved.Packs)
	}
	status, got, headers := e.packRequest(http.MethodGet, "/v1/sticker-packs/"+testPackID+"/bundle",
		a2.Token, a2.ID, nil, nil)
	if status != http.StatusOK || !bytes.Equal(got, firstBundle) {
		t.Fatalf("owner fetch: status %d, %d bytes", status, len(got))
	}
	if headers.Get("X-Nexus-Pack-Revision") != "1" {
		t.Fatalf("revision header: %q", headers.Get("X-Nexus-Pack-Revision"))
	}

	// A stranger cannot fetch, and gets the same 404 as for a missing pack.
	status, _, _ = e.packRequest(http.MethodGet, "/v1/sticker-packs/"+testPackID+"/bundle",
		b1.Token, b1.ID, nil, nil)
	if status != http.StatusNotFound {
		t.Fatalf("stranger fetch: status %d", status)
	}
	status, _, _ = e.packRequest(http.MethodGet, "/v1/sticker-packs/"+testPackID+"/bundle",
		b1.Token, b1.ID, nil, map[string]string{"X-Nexus-Pack-Token": "not-the-token"})
	if status != http.StatusNotFound {
		t.Fatalf("wrong token fetch: status %d", status)
	}
	// Unauthenticated access is refused before the token is even considered.
	status, _, _ = e.packRequest(http.MethodGet, "/v1/sticker-packs/"+testPackID+"/bundle",
		"", "", nil, map[string]string{"X-Nexus-Pack-Token": token})
	if status != http.StatusUnauthorized {
		t.Fatalf("unauthenticated fetch: status %d", status)
	}

	// The capability token from the MLS message lets a recipient preview the
	// pack before saving.
	status, got, _ = e.packRequest(http.MethodGet, "/v1/sticker-packs/"+testPackID+"/bundle",
		b1.Token, b1.ID, nil, map[string]string{"X-Nexus-Pack-Token": token})
	if status != http.StatusOK || !bytes.Equal(got, firstBundle) {
		t.Fatalf("token preview fetch: status %d", status)
	}
	status, _, _ = e.packRequest(http.MethodGet, "/v1/sticker-packs/"+testPackID+"/bundle",
		c1.Token, c1.ID, nil, map[string]string{"X-Nexus-Pack-Token": token})
	if status != http.StatusOK {
		t.Fatalf("token preview for carol: status %d", status)
	}

	// Saving with a wrong token must not grant access or leak that the pack
	// exists; saving with the right token is idempotent and creates one row.
	bobWrap := bytes.Repeat([]byte{0x22}, 60)
	saveBody, _ := json.Marshal(map[string]string{
		"token": "wrong-token-wrong-token-wrong-token", "key_wrap": base64.StdEncoding.EncodeToString(bobWrap),
	})
	status, raw, _ = e.packRequest(http.MethodPost, "/v1/sticker-packs/"+testPackID+"/save",
		b1.Token, b1.ID, saveBody, map[string]string{"Content-Type": "application/json"})
	if status != http.StatusNotFound {
		t.Fatalf("save wrong token: status %d: %s", status, raw)
	}
	goodSave, _ := json.Marshal(map[string]string{
		"token": token, "key_wrap": base64.StdEncoding.EncodeToString(bobWrap),
	})
	for attempt := 0; attempt < 2; attempt++ {
		status, raw, _ = e.packRequest(http.MethodPost, "/v1/sticker-packs/"+testPackID+"/save",
			b1.Token, b1.ID, goodSave, map[string]string{"Content-Type": "application/json"})
		if status != http.StatusOK {
			t.Fatalf("save attempt %d: status %d: %s", attempt, status, raw)
		}
	}
	saved = stickerPackSavedList{}
	e.do(http.MethodGet, "/v1/sticker-packs/saved", b1.Token, b1.ID, nil, http.StatusOK, &saved)
	if len(saved.Packs) != 1 {
		t.Fatalf("bob saved packs after double save: %d", len(saved.Packs))
	}
	if saved.Packs[0].Role != "saved" || !saved.Packs[0].Available || saved.Packs[0].OwnerID != alice.UserID {
		t.Fatalf("bob saved view: %+v", saved.Packs[0])
	}
	if saved.Packs[0].KeyWrap != base64.StdEncoding.EncodeToString(bobWrap) {
		t.Fatalf("bob key wrap not preserved")
	}

	// Bob's second device lists the pack and can fetch it without any token:
	// the saved row is the authorization.
	e.do(http.MethodGet, "/v1/sticker-packs/saved", b2.Token, b2.ID, nil, http.StatusOK, &saved)
	if len(saved.Packs) != 1 {
		t.Fatalf("bob second device saved packs: %d", len(saved.Packs))
	}
	status, got, _ = e.packRequest(http.MethodGet, "/v1/sticker-packs/"+testPackID+"/bundle",
		b2.Token, b2.ID, nil, nil)
	if status != http.StatusOK || !bytes.Equal(got, firstBundle) {
		t.Fatalf("bob second device fetch: status %d", status)
	}

	// Update: composition changes, revision bumps, old bundle is replaced.
	secondBundle := make([]byte, 9000)
	for i := range secondBundle {
		secondBundle[i] = byte(255 - i)
	}
	status, raw, _ = e.packRequest(http.MethodPut, "/v1/sticker-packs/"+testPackID+"/bundle",
		a2.Token, a2.ID, secondBundle, packHeaders(token, ownerWrap, 1))
	if status != http.StatusOK {
		t.Fatalf("update: status %d: %s", status, raw)
	}
	if err := json.Unmarshal(raw, &created); err != nil {
		t.Fatal(err)
	}
	if created.Revision != 2 || created.BundleSize != len(secondBundle) {
		t.Fatalf("update response: %+v", created)
	}
	// A stale revision is rejected with the current revision in a header, and
	// the stored bytes stay untouched.
	status, raw, headers = e.packRequest(http.MethodPut, "/v1/sticker-packs/"+testPackID+"/bundle",
		a1.Token, a1.ID, firstBundle, packHeaders(token, ownerWrap, 1))
	if status != http.StatusConflict || headers.Get("X-Nexus-Pack-Current-Revision") != "2" {
		t.Fatalf("stale update: status %d, header %q: %s", status, headers.Get("X-Nexus-Pack-Current-Revision"), raw)
	}
	// Somebody else cannot overwrite the pack.
	status, _, _ = e.packRequest(http.MethodPut, "/v1/sticker-packs/"+testPackID+"/bundle",
		b1.Token, b1.ID, firstBundle, packHeaders(token, bobWrap, 2))
	if status != http.StatusForbidden {
		t.Fatalf("foreign update: status %d", status)
	}
	// Bob sees the new revision in his collection and receives the new bytes
	// on both devices.
	saved = stickerPackSavedList{}
	e.do(http.MethodGet, "/v1/sticker-packs/saved", b2.Token, b2.ID, nil, http.StatusOK, &saved)
	if len(saved.Packs) != 1 || saved.Packs[0].Revision != 2 {
		t.Fatalf("bob revision after update: %+v", saved.Packs)
	}
	status, got, _ = e.packRequest(http.MethodGet, "/v1/sticker-packs/"+testPackID+"/bundle",
		b2.Token, b2.ID, nil, nil)
	if status != http.StatusOK || !bytes.Equal(got, secondBundle) {
		t.Fatalf("bob fetch after update: status %d", status)
	}

	// Removing from the personal collection revokes the saved-row access but
	// not the capability token (the token is still the thing that was shared).
	status, raw, _ = e.packRequest(http.MethodDelete, "/v1/sticker-packs/"+testPackID+"/save",
		b1.Token, b1.ID, nil, nil)
	if status != http.StatusOK {
		t.Fatalf("remove saved: status %d: %s", status, raw)
	}
	status, _, _ = e.packRequest(http.MethodGet, "/v1/sticker-packs/"+testPackID+"/bundle",
		b1.Token, b1.ID, nil, nil)
	if status != http.StatusNotFound {
		t.Fatalf("fetch after removal: status %d", status)
	}
	saved = stickerPackSavedList{}
	e.do(http.MethodGet, "/v1/sticker-packs/saved", b1.Token, b1.ID, nil, http.StatusOK, &saved)
	if len(saved.Packs) != 0 {
		t.Fatalf("bob saved packs after removal: %d", len(saved.Packs))
	}
	// Re-adding the same pack is allowed and still yields exactly one row.
	status, raw, _ = e.packRequest(http.MethodPost, "/v1/sticker-packs/"+testPackID+"/save",
		b1.Token, b1.ID, goodSave, map[string]string{"Content-Type": "application/json"})
	if status != http.StatusOK {
		t.Fatalf("re-add: status %d: %s", status, raw)
	}
	saved = stickerPackSavedList{}
	e.do(http.MethodGet, "/v1/sticker-packs/saved", b1.Token, b1.ID, nil, http.StatusOK, &saved)
	if len(saved.Packs) != 1 {
		t.Fatalf("bob saved packs after re-add: %d", len(saved.Packs))
	}

	// A rotated capability token invalidates the previous shared link.
	rotated := randomToken(t)
	status, raw, _ = e.packRequest(http.MethodPut, "/v1/sticker-packs/"+testPackID+"/bundle",
		a1.Token, a1.ID, secondBundle, packHeaders(rotated, ownerWrap, 2))
	if status != http.StatusOK {
		t.Fatalf("rotate token update: status %d: %s", status, raw)
	}
	status, _, _ = e.packRequest(http.MethodGet, "/v1/sticker-packs/"+testPackID+"/bundle",
		c1.Token, c1.ID, nil, map[string]string{"X-Nexus-Pack-Token": token})
	if status != http.StatusNotFound {
		t.Fatalf("old token after rotation: status %d", status)
	}
	status, _, _ = e.packRequest(http.MethodGet, "/v1/sticker-packs/"+testPackID+"/bundle",
		c1.Token, c1.ID, nil, map[string]string{"X-Nexus-Pack-Token": rotated})
	if status != http.StatusOK {
		t.Fatalf("new token after rotation: status %d", status)
	}
	// Bob's saved row still grants access despite the rotation.
	status, _, _ = e.packRequest(http.MethodGet, "/v1/sticker-packs/"+testPackID+"/bundle",
		b1.Token, b1.ID, nil, nil)
	if status != http.StatusOK {
		t.Fatalf("saved row after rotation: status %d", status)
	}

	// Owner delete: only the owner may. Bob's saved row survives so his client
	// can show "unavailable"; the owner no longer sees the pack.
	status, _, _ = e.packRequest(http.MethodDelete, "/v1/sticker-packs/"+testPackID,
		b1.Token, b1.ID, nil, nil)
	if status != http.StatusForbidden {
		t.Fatalf("foreign delete: status %d", status)
	}
	status, raw, _ = e.packRequest(http.MethodDelete, "/v1/sticker-packs/"+testPackID,
		a1.Token, a1.ID, nil, nil)
	if status != http.StatusOK {
		t.Fatalf("owner delete: status %d: %s", status, raw)
	}
	saved = stickerPackSavedList{}
	e.do(http.MethodGet, "/v1/sticker-packs/saved", a2.Token, a2.ID, nil, http.StatusOK, &saved)
	if len(saved.Packs) != 0 {
		t.Fatalf("owner packs after delete: %+v", saved.Packs)
	}
	saved = stickerPackSavedList{}
	e.do(http.MethodGet, "/v1/sticker-packs/saved", b2.Token, b2.ID, nil, http.StatusOK, &saved)
	if len(saved.Packs) != 1 || saved.Packs[0].Available {
		t.Fatalf("bob view after owner delete: %+v", saved.Packs)
	}
	status, _, _ = e.packRequest(http.MethodGet, "/v1/sticker-packs/"+testPackID+"/bundle",
		b2.Token, b2.ID, nil, map[string]string{"X-Nexus-Pack-Token": rotated})
	if status != http.StatusNotFound {
		t.Fatalf("fetch after owner delete: status %d", status)
	}
	// Deleting the pack marks it deleted; a re-save cannot resurrect it.
	status, raw, _ = e.packRequest(http.MethodPost, "/v1/sticker-packs/"+testPackID+"/save",
		b1.Token, b1.ID, goodSave, map[string]string{"Content-Type": "application/json"})
	if status != http.StatusNotFound {
		t.Fatalf("save after delete: status %d: %s", status, raw)
	}
	status, raw, _ = e.packRequest(http.MethodDelete, "/v1/sticker-packs/"+testPackID+"/save",
		b2.Token, b2.ID, nil, nil)
	if status != http.StatusOK {
		t.Fatalf("remove saved after delete: status %d: %s", status, raw)
	}
	saved = stickerPackSavedList{}
	e.do(http.MethodGet, "/v1/sticker-packs/saved", b2.Token, b2.ID, nil, http.StatusOK, &saved)
	if len(saved.Packs) != 0 {
		t.Fatalf("bob packs after removing unavailable entry: %+v", saved.Packs)
	}
}

func TestStickerPackValidationAndOwnership(t *testing.T) {
	e := newEnv(t)
	alice := e.register("alicepack2")
	bob := e.register("bobpack2")
	a1 := e.login(alice, delivery.NewULID(), "Alice iPhone")
	b1 := e.login(bob, delivery.NewULID(), "Bob iPhone")

	token := randomToken(t)
	wrap := bytes.Repeat([]byte{0x33}, 60)
	bundle := []byte("opaque sticker pack ciphertext")
	validPath := "/v1/sticker-packs/" + testPackID + "/bundle"

	cases := []struct {
		name    string
		path    string
		body    []byte
		headers map[string]string
		want    int
	}{
		{"bad id", "/v1/sticker-packs/custom-mine/bundle", bundle, packHeaders(token, wrap, 0), http.StatusBadRequest},
		{"builtin id", "/v1/sticker-packs/builtin-emotions/bundle", bundle, packHeaders(token, wrap, 0), http.StatusBadRequest},
		{"short id", "/v1/sticker-packs/abc/bundle", bundle, packHeaders(token, wrap, 0), http.StatusBadRequest},
		{"empty bundle", validPath, nil, packHeaders(token, wrap, 0), http.StatusBadRequest},
		{"bad token hash", validPath, bundle,
			map[string]string{"Content-Type": "application/octet-stream",
				"X-Nexus-Pack-Token-Hash": "AAAA",
				"X-Nexus-Pack-Key-Wrap":   base64.StdEncoding.EncodeToString(wrap)}, http.StatusBadRequest},
		{"missing key wrap", validPath, bundle,
			map[string]string{"Content-Type": "application/octet-stream",
				"X-Nexus-Pack-Token-Hash": tokenHashB64(token)}, http.StatusBadRequest},
		{"short key wrap", validPath, bundle,
			map[string]string{"Content-Type": "application/octet-stream",
				"X-Nexus-Pack-Token-Hash": tokenHashB64(token),
				"X-Nexus-Pack-Key-Wrap":   base64.StdEncoding.EncodeToString([]byte{1, 2, 3})}, http.StatusBadRequest},
		{"bad expected revision", validPath, bundle,
			map[string]string{"Content-Type": "application/octet-stream",
				"X-Nexus-Pack-Token-Hash":        tokenHashB64(token),
				"X-Nexus-Pack-Key-Wrap":          base64.StdEncoding.EncodeToString(wrap),
				"X-Nexus-Pack-Expected-Revision": "not-a-number"}, http.StatusBadRequest},
		{"create with expected revision", validPath, bundle, packHeaders(token, wrap, 3), http.StatusConflict},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			status, raw, _ := e.packRequest(http.MethodPut, tc.path, a1.Token, a1.ID, tc.body, tc.headers)
			if status != tc.want {
				t.Fatalf("status %d want %d: %s", status, tc.want, raw)
			}
		})
	}

	// Nothing was created by the failed attempts.
	var saved stickerPackSavedList
	e.do(http.MethodGet, "/v1/sticker-packs/saved", a1.Token, a1.ID, nil, http.StatusOK, &saved)
	if len(saved.Packs) != 0 {
		t.Fatalf("failed uploads created rows: %+v", saved.Packs)
	}

	// Publish, then check that unknown fields in save are rejected and missing
	// token/key_wrap are handled without touching the collection.
	status, raw, _ := e.packRequest(http.MethodPut, validPath, a1.Token, a1.ID, bundle, packHeaders(token, wrap, 0))
	if status != http.StatusCreated {
		t.Fatalf("publish: status %d: %s", status, raw)
	}
	badBody, _ := json.Marshal(map[string]string{"token": token, "key_wrap": base64.StdEncoding.EncodeToString(wrap), "extra": "no"})
	status, _, _ = e.packRequest(http.MethodPost, "/v1/sticker-packs/"+testPackID+"/save",
		b1.Token, b1.ID, badBody, map[string]string{"Content-Type": "application/json"})
	if status != http.StatusBadRequest {
		t.Fatalf("save with unknown field: status %d", status)
	}
	shortBody, _ := json.Marshal(map[string]string{"token": "short", "key_wrap": base64.StdEncoding.EncodeToString(wrap)})
	status, _, _ = e.packRequest(http.MethodPost, "/v1/sticker-packs/"+testPackID+"/save",
		b1.Token, b1.ID, shortBody, map[string]string{"Content-Type": "application/json"})
	if status != http.StatusBadRequest {
		t.Fatalf("save with short token: status %d", status)
	}
	// Save on an unknown pack answers like a wrong token.
	goodBody, _ := json.Marshal(map[string]string{"token": token, "key_wrap": base64.StdEncoding.EncodeToString(wrap)})
	status, _, _ = e.packRequest(http.MethodPost, "/v1/sticker-packs/7f3d2c1a-9b8e-4f6a-8c5d-1e2f3a4b5000/save",
		b1.Token, b1.ID, goodBody, map[string]string{"Content-Type": "application/json"})
	if status != http.StatusNotFound {
		t.Fatalf("save unknown pack: status %d", status)
	}
	// An owner cannot be locked out by a missing "saved" row: the owner's row
	// is written together with the pack.
	e.do(http.MethodGet, "/v1/sticker-packs/saved", a1.Token, a1.ID, nil, http.StatusOK, &saved)
	if len(saved.Packs) != 1 || saved.Packs[0].Role != "owner" {
		t.Fatalf("owner row missing after publish: %+v", saved.Packs)
	}

	// The owner's "remove from collection" deletes the shared copy, so a
	// recipient can no longer add it, while a stranger never could.
	status, raw, _ = e.packRequest(http.MethodDelete, "/v1/sticker-packs/"+testPackID+"/save",
		a1.Token, a1.ID, nil, nil)
	if status != http.StatusOK {
		t.Fatalf("owner remove: status %d: %s", status, raw)
	}
	status, _, _ = e.packRequest(http.MethodGet, validPath, b1.Token, b1.ID, nil,
		map[string]string{"X-Nexus-Pack-Token": token})
	if status != http.StatusNotFound {
		t.Fatalf("fetch after owner removal: status %d", status)
	}
	status, _, _ = e.packRequest(http.MethodPost, "/v1/sticker-packs/"+testPackID+"/save",
		b1.Token, b1.ID, goodBody, map[string]string{"Content-Type": "application/json"})
	if status != http.StatusNotFound {
		t.Fatalf("save after owner removal: status %d", status)
	}
}
