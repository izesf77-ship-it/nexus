package mvp

import (
	"bytes"
	"encoding/json"
	"image"
	"image/color"
	"image/png"
	"mime/multipart"
	"net/http"
	"strings"
	"testing"
)

func testPNG(t *testing.T, size int) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, size, size))
	for x := 0; x < size; x++ {
		for y := 0; y < size; y++ {
			img.Set(x, y, color.RGBA{R: uint8(x), G: uint8(y), B: 120, A: 255})
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func (e *env) uploadAvatar(token, deviceID string, data []byte) (int, []byte) {
	return e.uploadPhoto("/v1/users/me/avatar", token, deviceID, data)
}

func (e *env) uploadPhoto(path, token, deviceID string, data []byte) (int, []byte) {
	e.t.Helper()
	var body bytes.Buffer
	writer := multipart.NewWriter(&body)
	part, err := writer.CreateFormFile("file", "avatar.png")
	if err != nil {
		e.t.Fatal(err)
	}
	if _, err := part.Write(data); err != nil {
		e.t.Fatal(err)
	}
	_ = writer.Close()

	req, _ := http.NewRequest(http.MethodPost, e.http.URL+path, &body)
	req.Header.Set("Content-Type", writer.FormDataContentType())
	req.Header.Set("Authorization", "Bearer "+token)
	if deviceID != "" {
		req.Header.Set("X-Device-Id", deviceID)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatal(err)
	}
	defer resp.Body.Close()
	var out bytes.Buffer
	_, _ = out.ReadFrom(resp.Body)
	return resp.StatusCode, out.Bytes()
}

// A handle is an address, not a nickname: letters only, long enough to be
// worth typing, and never one of the names the service itself answers to.
func TestUpdateMeValidatesAndChangesUsername(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alice"), "Alice iPhone")
	carol := e.register("carol")

	change := func(name string, want int) *User {
		t.Helper()
		var got User
		e.do(http.MethodPatch, "/v1/users/me", alice.Token, alice.ID,
			map[string]any{"username": name}, want, &got)
		return &got
	}

	change("alice2", http.StatusBadRequest)
	change("ali", http.StatusBadRequest)
	change("alice_smith", http.StatusBadRequest)
	change("alice-smith", http.StatusBadRequest)
	change("support", http.StatusConflict)
	change("nexus", http.StatusConflict)
	change("carol", http.StatusConflict)

	updated := change("alice", http.StatusOK)
	if updated == nil || updated.Username != "alice" {
		t.Fatalf("unchanged handle must be accepted, got %+v", updated)
	}

	updated = change("alicewonder", http.StatusOK)
	if updated.Username != "alicewonder" {
		t.Fatalf("username = %q, want alicewonder", updated.Username)
	}
	var me User
	e.do(http.MethodGet, "/v1/users/me", alice.Token, alice.ID, nil, http.StatusOK, &me)
	if me.Username != "alicewonder" {
		t.Fatalf("GET /users/me username = %q", me.Username)
	}
	if carol.Username != "carol" {
		t.Fatalf("carol was renamed by someone else: %q", carol.Username)
	}

	// The old handle is free again, the new one resolves.
	e.do(http.MethodGet, "/v1/lookup/username/alicewonder", "", "", nil, http.StatusOK, nil)
	e.do(http.MethodGet, "/v1/lookup/username/alice", "", "", nil, http.StatusNotFound, nil)
}

func TestUpdateMeIsPartial(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alice"), "Alice iPhone")
	e.do(http.MethodPatch, "/v1/users/me", alice.Token, alice.ID,
		map[string]any{"bio": "keep me"}, http.StatusOK, nil)

	// Changing only the name must not wipe the bio, and vice versa.
	var got User
	e.do(http.MethodPatch, "/v1/users/me", alice.Token, alice.ID,
		map[string]any{"display_name": "Alice A."}, http.StatusOK, &got)
	if got.Bio != "keep me" {
		t.Fatalf("bio was erased by a name-only update: %q", got.Bio)
	}
	if got.DisplayName != "Alice A." {
		t.Fatalf("display name = %q", got.DisplayName)
	}
	e.do(http.MethodPatch, "/v1/users/me", alice.Token, alice.ID,
		map[string]any{"bio": "new bio"}, http.StatusOK, &got)
	if got.DisplayName != "Alice A." || got.Bio != "new bio" {
		t.Fatalf("partial update mixed fields: %+v", got)
	}
}

func TestAvatarUploadIsVisibleToOthersAndRemovable(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alice"), "Alice iPhone")
	bob := e.feedDevice(e.register("bobby"), "Bob iPhone")

	status, body := e.uploadAvatar(alice.Token, alice.ID, testPNG(t, 64))
	if status != http.StatusOK {
		t.Fatalf("upload status %d: %s", status, body)
	}
	var updated User
	if err := json.Unmarshal(body, &updated); err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(updated.AvatarURL, "/v1/feed/media/") {
		t.Fatalf("avatar_url = %q", updated.AvatarURL)
	}

	// The photo is public bytes, exactly like a post attachment.
	resp, err := http.Get(e.http.URL + updated.AvatarURL)
	if err != nil {
		t.Fatal(err)
	}
	raw := make([]byte, 8)
	_, _ = resp.Body.Read(raw)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || !bytes.Equal(raw[:8], []byte{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A}) {
		t.Fatalf("avatar fetch: status %d, magic %x", resp.StatusCode, raw)
	}

	// Every surface that carries a user must carry the photo, otherwise the
	// chat list and the feed would disagree about what a person looks like.
	var seen User
	e.do(http.MethodGet, "/v1/users/"+alice.Acc.UserID, bob.Token, bob.ID, nil, http.StatusOK, &seen)
	if seen.AvatarURL != updated.AvatarURL {
		t.Fatalf("public profile avatar = %q, want %q", seen.AvatarURL, updated.AvatarURL)
	}
	var searched []User
	e.do(http.MethodGet, "/v1/users/search?q=ali", bob.Token, bob.ID, nil, http.StatusOK, &searched)
	found := false
	for _, u := range searched {
		if u.ID == alice.Acc.UserID {
			found = u.AvatarURL == updated.AvatarURL
		}
	}
	if !found {
		t.Fatalf("search did not carry the avatar: %+v", searched)
	}

	// Replacing retires the old blob instead of leaving it fetchable forever.
	status, body = e.uploadAvatar(alice.Token, alice.ID, testPNG(t, 96))
	if status != http.StatusOK {
		t.Fatalf("second upload status %d: %s", status, body)
	}
	var second User
	_ = json.Unmarshal(body, &second)
	if second.AvatarURL == updated.AvatarURL {
		t.Fatal("second upload returned the first media id")
	}
	if resp, err := http.Get(e.http.URL + updated.AvatarURL); err == nil {
		resp.Body.Close()
		if resp.StatusCode != http.StatusNotFound {
			t.Fatalf("old avatar still served: %d", resp.StatusCode)
		}
	}

	var cleared User
	e.do(http.MethodDelete, "/v1/users/me/avatar", alice.Token, alice.ID, nil, http.StatusOK, &cleared)
	if cleared.AvatarURL != "" {
		t.Fatalf("avatar_url after delete = %q", cleared.AvatarURL)
	}
}

func TestAvatarRejectsNonImage(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alice"), "Alice iPhone")
	status, body := e.uploadAvatar(alice.Token, alice.ID, []byte("not an image at all"))
	if status != http.StatusUnsupportedMediaType {
		t.Fatalf("status %d, want 415: %s", status, body)
	}
}

func TestAvatarCannotBeSomeoneElsesMedia(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alice"), "Alice iPhone")
	bob := e.feedDevice(e.register("bobby"), "Bob iPhone")

	status, body := e.uploadAvatar(alice.Token, alice.ID, testPNG(t, 32))
	if status != http.StatusOK {
		t.Fatalf("upload: %d %s", status, body)
	}
	var aliceUser User
	_ = json.Unmarshal(body, &aliceUser)
	mediaID := strings.TrimPrefix(aliceUser.AvatarURL, "/v1/feed/media/")

	// Bob knows the id but must not be able to wear Alice's face.
	var out map[string]any
	e.do(http.MethodPatch, "/v1/users/me", bob.Token, bob.ID,
		map[string]any{"avatar_media_id": mediaID}, http.StatusBadRequest, &out)
}

func TestProfileGallery(t *testing.T) {
	e := newEnv(t)
	alice := e.feedDevice(e.register("alice"), "phone")
	bob := e.feedDevice(e.register("bobby"), "other")
	const route = "/v1/users/me/photos"
	list := func() []string {
		var ids []string
		e.do("GET", "/v1/users/"+alice.Acc.UserID+"/photos", bob.Token, bob.ID, nil, 200, &ids)
		return ids
	}
	if len(list()) != 0 {
		t.Fatal("unexpected initial gallery")
	}
	for i := 0; i < 19; i++ {
		path := route
		if i == 0 {
			path = "/v1/users/me/avatar"
		}
		status, body := e.uploadPhoto(path, alice.Token, alice.ID, testPNG(t, 32+i))
		if status != 200 {
			t.Fatalf("photo %d: %d %s", i, status, body)
		}
	}
	results := make(chan int, 2)
	image := testPNG(t, 80)
	for range 2 {
		go func() { status, _ := e.uploadPhoto(route, alice.Token, alice.ID, image); results <- status }()
	}
	a, b := <-results, <-results
	if !(a == 200 && b == 409 || b == 200 && a == 409) {
		t.Fatalf("limit race %d/%d", a, b)
	}
	ids := list()
	if len(ids) != 20 {
		t.Fatalf("got %d", len(ids))
	}
	old := ids[19]
	e.do("PUT", route+"/"+old+"/primary", bob.Token, bob.ID, nil, 404, nil)
	e.do("DELETE", route+"/"+old, bob.Token, bob.ID, nil, 404, nil)
	var user User
	e.do("PUT", route+"/"+old+"/primary", alice.Token, alice.ID, nil, 200, &user)
	if user.AvatarURL != avatarPath(&old) || list()[0] != old {
		t.Fatal("primary not reflected")
	}
	e.do("DELETE", route+"/"+ids[8], alice.Token, alice.ID, nil, 200, &user)
	if user.AvatarURL != avatarPath(&old) || len(list()) != 19 {
		t.Fatal("deleted wrong photo")
	}
	e.do("DELETE", route+"/"+old, alice.Token, alice.ID, nil, 200, &user)
	if user.AvatarURL != avatarPath(&ids[0]) || len(list()) != 18 {
		t.Fatal("no successor")
	}
	e.do("DELETE", "/v1/users/me/avatar", alice.Token, alice.ID, nil, 200, &user)
	if user.AvatarURL != avatarPath(&ids[1]) || len(list()) != 17 {
		t.Fatal("legacy delete")
	}
	for _, id := range list() {
		user = User{}
		e.do("DELETE", route+"/"+id, alice.Token, alice.ID, nil, 200, &user)
	}
	if len(list()) != 0 || user.AvatarURL != "" {
		t.Fatal("last deletion")
	}
}
