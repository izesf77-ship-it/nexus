package mvp

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"github.com/nexusgram/nexus/internal/poc/delivery"
	"os"
	"testing"
)

func TestStickerLibraryIsolationAndRevision(t *testing.T) {
	e := newEnv(t)
	a := e.register("stickera")
	a1 := e.login(a, delivery.NewULID(), "phone")
	a2 := e.login(a, delivery.NewULID(), "desktop")
	b := e.login(e.register("stickerb"), delivery.NewULID(), "other")
	const path = "/v1/stickers/library"
	if code, _, _ := e.packRequest("GET", path, "", "", nil, nil); code != 401 {
		t.Fatal(code)
	}
	if code, _, _ := e.packRequest("PUT", path, a1.Token, a1.ID, []byte(`{"favorites":["abc"]}`), nil); code != 400 {
		t.Fatal(code)
	}
	sealed := bytes.Repeat([]byte{7}, 63)
	var body []byte
	for _, pair := range [][2]int{{0, 200}, {0, 409}, {1, 200}, {1, 409}} {
		body, _ = json.Marshal(stickerLibrary{Revision: int64(pair[0]), Blob: sealed})
		if code, _, _ := e.packRequest("PUT", path, a1.Token, a1.ID, body, nil); code != pair[1] {
			t.Fatal(code)
		}
	}
	for _, v := range []struct {
		token, device string
		expected      int64
	}{{a2.Token, a2.ID, 2}, {b.Token, b.ID, 0}} {
		code, raw, h := e.packRequest("GET", path, v.token, v.device, nil, nil)
		var doc stickerLibrary
		if code != 200 || json.Unmarshal(raw, &doc) != nil || doc.Revision != v.expected || h.Get("Cache-Control") != "private, no-store" || (v.expected == 2) != bytes.Equal(doc.Blob, sealed) {
			t.Fatal(code, string(raw))
		}
	}
	code, _, headers := e.packRequest("GET", "/v1/stickers/catalog", "", "", nil, nil)
	if code != 200 || headers.Get("ETag") == "" {
		t.Fatal(code)
	}
	if code, _, _ := e.packRequest("GET", "/v1/stickers/catalog", "", "", nil, map[string]string{"If-None-Match": headers.Get("ETag")}); code != 304 {
		t.Fatal(code)
	}
}

func TestStickerPublishedCatalog(t *testing.T) {
	if os.Getenv("NEXUS_TEST_PUBLISHED_STICKERS") != "1" {
		t.Skip("requires v1 fixtures in isolated test DB")
	}
	e := newEnv(t)
	status, b, _ := e.packRequest("GET", "/v1/stickers/catalog", "", "", nil, nil)
	var doc struct {
		Packs []struct {
			Stickers []struct{ SHA256, Preview string }
		}
	}
	if status != 200 || json.Unmarshal(b, &doc) != nil || len(doc.Packs) != 24 {
		t.Fatal(status, len(doc.Packs))
	}
	seen := map[string]bool{}
	for _, p := range doc.Packs {
		for _, s := range p.Stickers {
			for _, digest := range []string{s.SHA256, s.Preview} {
				if seen[digest] {
					continue
				}
				seen[digest] = true
				status, raw, h := e.packRequest("GET", "/v1/stickers/assets/"+digest, "", "", nil, nil)
				var a struct{ Data []byte }
				if status != 200 || json.Unmarshal(raw, &a) != nil || h.Get("ETag") != "\""+digest+"\"" {
					t.Fatal(status, digest)
				}
				sum := sha256.Sum256(a.Data)
				if hex.EncodeToString(sum[:]) != digest {
					t.Fatal(digest)
				}
			}
		}
	}
	if len(seen) != 1075 {
		t.Fatal(len(seen))
	}
}
