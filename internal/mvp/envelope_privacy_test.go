package mvp

import (
	"encoding/json"
	"net/http"
	"testing"

	"github.com/google/uuid"
)

func TestApplicationEnvelopeContract(t *testing.T) {
	for _, raw := range []string{`{"ciphertext_hex":"aa11"}`, " {\n \"ciphertext_hex\" : \"FF00ab\" }\t"} {
		if !applicationEnvelope.MatchString(raw) {
			t.Errorf("rejected valid envelope %q", raw)
		}
	}
	for _, raw := range []string{
		`null`, `{}`, `{"text":"sample"}`, `{"ciphertext_hex":""}`, `{"ciphertext_hex":"abc"}`,
		`{"ciphertext_hex":"xx"}`, `{"ciphertext_hex":11}`, `{"ciphertext_hex":"aa"}{}`,
		`{"ciphertext_hex":"aa","caption":"sample"}`, `{"ciphertext_hex":"aa","ciphertext_hex":"bb"}`,
	} {
		if applicationEnvelope.MatchString(raw) {
			t.Errorf("accepted unexpected envelope %q", raw)
		}
	}
}

func TestMessageAndEditRejectCleartextSidecars(t *testing.T) {
	e, alice, bob, chat := seedDialog(t)
	path := "/v1/chats/" + chat.ID + "/messages"
	sent := sendText(e, alice, chat.ID, "aa11")
	body := map[string]string{"ciphertext_hex": "bb22", "caption": "sample"}
	e.do(http.MethodPost, path, alice.Token, alice.ID, map[string]any{
		"client_msg_id": uuid.NewString(),
		"type":          "mls_application",
		"payload":       body,
	}, http.StatusBadRequest, nil)
	e.do(http.MethodPatch, path+"/"+sent.ID, alice.Token, alice.ID,
		map[string]any{"payload": body}, http.StatusBadRequest, nil)
	var page messagePage
	e.do(http.MethodGet, path, bob.Token, bob.ID, nil, http.StatusOK, &page)
	if len(page.Messages) != 1 || page.Messages[0].EditedAt != "" {
		t.Fatal("rejected requests changed recipient history")
	}
	var received map[string]string
	if err := json.Unmarshal(page.Messages[0].Payload, &received); err != nil || len(received) != 1 || received["ciphertext_hex"] != "aa11" {
		t.Fatal("original envelope changed")
	}
}
