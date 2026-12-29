package mvp

import (
	"bytes"
	"encoding/json"
	"github.com/nexusgram/nexus/internal/poc/delivery"
	"testing"
)

func TestPrivateWorkspaceIsolationAndRevision(t *testing.T) {
	e := newEnv(t)
	a := e.register("privatea")
	a1 := e.login(a, delivery.NewULID(), "phone")
	a2 := e.login(a, delivery.NewULID(), "desktop")
	b := e.login(e.register("privateb"), delivery.NewULID(), "other")
	const path = "/v1/users/me/workspace"
	if code, _, _ := e.packRequest("GET", path, "", "", nil, nil); code != 401 {
		t.Fatal(code)
	}
	if code, _, _ := e.packRequest("PUT", path, a1.Token, a1.ID, []byte(`{"favorites":["abc"]}`), nil); code != 400 {
		t.Fatal(code)
	}
	sealed := append([]byte("NXSV01"), bytes.Repeat([]byte{7}, 63)...)
	var body []byte
	for _, pair := range [][2]int{{0, 200}, {0, 409}, {1, 200}, {1, 409}} {
		body, _ = json.Marshal(workspaceSnapshot{Revision: int64(pair[0]), Blob: sealed})
		if code, _, _ := e.packRequest("PUT", path, a1.Token, a1.ID, body, nil); code != pair[1] {
			t.Fatal(code)
		}
	}
	for _, v := range []struct {
		token, device string
		expected      int64
	}{{a2.Token, a2.ID, 2}, {b.Token, b.ID, 0}} {
		code, raw, h := e.packRequest("GET", path, v.token, v.device, nil, nil)
		var doc workspaceSnapshot
		if code != 200 || json.Unmarshal(raw, &doc) != nil || doc.Revision != v.expected || h.Get("Cache-Control") != "private, no-store" || (v.expected == 2) != bytes.Equal(doc.Blob, sealed) {
			t.Fatal(code, string(raw))
		}
	}
	if code, _, _ := e.packRequest("PUT", path, b.Token, b.ID, body, nil); code != 409 {
		t.Fatal(code)
	}
	for _, rejected := range [][]byte{bytes.Repeat([]byte{7}, 63), sealed[:30], append(sealed, make([]byte, 524288)...)} {
		body, _ = json.Marshal(workspaceSnapshot{Blob: rejected})
		if code, _, _ := e.packRequest("PUT", path, b.Token, b.ID, body, nil); code != 400 {
			t.Fatal(code)
		}
	}
}
