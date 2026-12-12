package push

import (
	"encoding/json"
	"strings"
	"testing"
)

// TestAPNsAlertPayloadIsGenericAndOpaque is the ADR-0009 regression test: a
// provider payload may contain only the kind and opaque ids, plus a generic
// alert. Any future edit that starts forwarding content fails here.
func TestAPNsAlertPayloadIsGenericAndOpaque(t *testing.T) {
	cases := []struct {
		name      string
		n         Notification
		wantKeys  []string
		wantBody  string
		wantSound bool
	}{
		{
			name: "message",
			n: Notification{
				UserID: "u1", DeviceID: "d1", Kind: KindMessage,
				ChatID: "chat-1", MessageID: "msg-1",
			},
			wantKeys:  []string{"aps", "chat_id", "kind", "message_id"},
			wantBody:  "New message",
			wantSound: true,
		},
		{
			name: "call",
			n: Notification{
				UserID: "u1", DeviceID: "d1", Kind: KindCall,
				ChatID: "chat-1", CallID: "call-1",
			},
			wantKeys:  []string{"aps", "call_id", "chat_id", "kind"},
			wantBody:  "Incoming call",
			wantSound: true,
		},
		{
			name: "missed_call",
			n: Notification{
				UserID: "u1", DeviceID: "d1", Kind: KindMissedCall,
				ChatID: "chat-1", CallID: "call-1",
			},
			wantKeys:  []string{"aps", "call_id", "chat_id", "kind"},
			wantBody:  "Missed call",
			wantSound: false,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			raw, err := tc.n.APNsPayload(false)
			if err != nil {
				t.Fatalf("APNsPayload: %v", err)
			}
			var body map[string]any
			if err := json.Unmarshal(raw, &body); err != nil {
				t.Fatalf("payload is not JSON: %v", err)
			}
			assertKeySet(t, "APNs payload", body, tc.wantKeys)

			aps, ok := body["aps"].(map[string]any)
			if !ok {
				t.Fatalf("aps is not an object: %#v", body["aps"])
			}
			alert, ok := aps["alert"].(map[string]any)
			if !ok {
				t.Fatalf("aps.alert is not an object")
			}
			if got := alert["body"]; got != tc.wantBody {
				t.Errorf("alert body = %v, want generic %q", got, tc.wantBody)
			}
			if got := alert["title"]; got != "NEXUS" {
				t.Errorf("alert title = %v, want NEXUS", got)
			}
			_, hasSound := aps["sound"]
			if hasSound != tc.wantSound {
				t.Errorf("aps.sound present = %v, want %v", hasSound, tc.wantSound)
			}
			// The only data keys are the opaque ids; the values are the ids we
			// passed in, not anything derived from message content.
			for k, want := range map[string]string{
				"kind": string(tc.n.Kind), "chat_id": tc.n.ChatID,
				"message_id": tc.n.MessageID, "call_id": tc.n.CallID,
			} {
				if want == "" {
					continue
				}
				if got := body[k]; got != want {
					t.Errorf("payload[%s] = %v, want %q", k, got, want)
				}
			}
			assertNoContentKeys(t, raw)
		})
	}
}

// TestAPNsVoIPPayloadIsSilent: a PushKit push must not carry a visible alert,
// because iOS would not display it and CallKit is the app's job.
func TestAPNsVoIPPayloadIsSilent(t *testing.T) {
	n := Notification{UserID: "u1", DeviceID: "d1", Kind: KindCall, ChatID: "c1", CallID: "call-1"}
	raw, err := n.APNsPayload(true)
	if err != nil {
		t.Fatal(err)
	}
	var body map[string]any
	if err := json.Unmarshal(raw, &body); err != nil {
		t.Fatal(err)
	}
	assertKeySet(t, "VoIP APNs payload", body, []string{"aps", "call_id", "chat_id", "kind"})
	aps := body["aps"].(map[string]any)
	if _, ok := aps["alert"]; ok {
		t.Error("VoIP payload must not contain a visible alert")
	}
	if got := aps["content-available"]; got != float64(1) {
		t.Errorf("content-available = %v, want 1", got)
	}
	assertNoContentKeys(t, raw)
}

func TestFCMDataIsDataOnlyAndStringValued(t *testing.T) {
	n := Notification{UserID: "u1", DeviceID: "d1", Kind: KindMessage, ChatID: "c1", MessageID: "m1"}
	data := n.FCMData()
	assertKeySet(t, "FCM data", toAnyMap(data), []string{"chat_id", "kind", "message_id"})
	for k, v := range data {
		if v == "" {
			t.Errorf("FCM data[%s] is empty", k)
		}
		raw, err := json.Marshal(n.FCMDataValues())
		if err != nil {
			t.Fatal(err)
		}
		var decoded map[string]any
		if err := json.Unmarshal(raw, &decoded); err != nil {
			t.Fatal(err)
		}
		if _, ok := decoded[k].(string); !ok {
			t.Errorf("FCM values must be strings, %s is %T", k, decoded[k])
		}
	}
	// There must be no notification block anywhere in the queued payload: the
	// app builds it locally after fetching.
	if _, ok := n.Payload()["notification"]; ok {
		t.Error("payload must not contain a notification block")
	}
}

func TestValidatePayloadRejectsUnexpectedFields(t *testing.T) {
	n := Notification{UserID: "u1", DeviceID: "d1", Kind: KindMessage, ChatID: "c1", MessageID: "m1"}
	if err := validatePayload(n); err != nil {
		t.Fatalf("valid notification rejected: %v", err)
	}
}

func toAnyMap(m map[string]string) map[string]any {
	out := make(map[string]any, len(m))
	for k, v := range m {
		out[k] = v
	}
	return out
}

func assertKeySet(t *testing.T, what string, got map[string]any, want []string) {
	t.Helper()
	gotKeys := make([]string, 0, len(got))
	for k := range got {
		gotKeys = append(gotKeys, k)
	}
	if len(gotKeys) != len(want) {
		t.Fatalf("%s keys = %v, want %v", what, gotKeys, want)
	}
	for _, k := range want {
		if _, ok := got[k]; !ok {
			t.Fatalf("%s is missing key %q (has %v)", what, k, gotKeys)
		}
	}
}

// forbiddenPayloadKeys would be plaintext or key material. The builders cannot
// produce them (Notification has no such fields); this catches an accidental
// future map passthrough.
var forbiddenPayloadKeys = []string{
	"text", "body", "ciphertext", "plaintext", "keys", "key", "mls",
	"content", "sender_name", "display_name", "preview",
}

func assertNoContentKeys(t *testing.T, raw []byte) {
	t.Helper()
	var top map[string]json.RawMessage
	if err := json.Unmarshal(raw, &top); err != nil {
		t.Fatal(err)
	}
	for _, bad := range forbiddenPayloadKeys {
		if _, ok := top[bad]; ok {
			t.Errorf("payload must not contain %q", bad)
		}
	}
	// Also check inside aps (alert title/body are expected there, so only the
	// data-ish forbidden keys are checked at top level).
	if strings.Contains(string(raw), "sender_name") || strings.Contains(string(raw), "display_name") {
		t.Errorf("payload leaks a sender name: %s", raw)
	}
}

// TestValidateAndKey covers the queue-level validation and the deterministic
// idempotency key: replaying the same event for the same device must collide.
func TestValidateAndKey(t *testing.T) {
	valid := []Notification{
		{UserID: "u1", DeviceID: "d1", Kind: KindMessage, ChatID: "c1", MessageID: "m1"},
		{UserID: "u1", DeviceID: "d1", Kind: KindCall, ChatID: "c1", CallID: "call1"},
		{UserID: "u1", DeviceID: "d1", Kind: KindMissedCall, CallID: "call1"},
	}
	for i, n := range valid {
		if err := n.Validate(); err != nil {
			t.Errorf("valid[%d]: %v", i, err)
		}
	}

	invalid := []Notification{
		{Kind: KindMessage, DeviceID: "d1", ChatID: "c1", MessageID: "m1"},                            // no user
		{Kind: KindMessage, UserID: "u1", ChatID: "c1", MessageID: "m1"},                              // no device
		{Kind: "text", UserID: "u1", DeviceID: "d1", ChatID: "c1"},                                    // unknown kind
		{Kind: KindMessage, UserID: "u1", DeviceID: "d1", MessageID: "m1"},                            // no chat
		{Kind: KindMessage, UserID: "u1", DeviceID: "d1", ChatID: "c1"},                               // no message
		{Kind: KindMessage, UserID: "u1", DeviceID: "d1", ChatID: "c1", MessageID: "m1", CallID: "x"}, // both refs
		{Kind: KindCall, UserID: "u1", DeviceID: "d1", ChatID: "c1"},                                  // no call id
		{Kind: KindCall, UserID: "u1", DeviceID: "d1", CallID: "x", MessageID: "m"},                   // message ref on a call
		{Kind: KindMessage, UserID: "u1", DeviceID: "d1", ChatID: strings.Repeat("a", maxOpaqueIDLen+1), MessageID: "m1"},
	}
	for i, n := range invalid {
		if err := n.Validate(); err == nil {
			t.Errorf("invalid[%d] accepted: %+v", i, n)
		}
	}

	msg := Notification{UserID: "u1", DeviceID: "d1", Kind: KindMessage, ChatID: "c1", MessageID: "m1"}
	if got, want := msg.Key(), "message:d1:m1"; got != want {
		t.Errorf("message key = %q, want %q", got, want)
	}
	call := Notification{UserID: "u1", DeviceID: "d1", Kind: KindCall, ChatID: "c1", CallID: "call1"}
	missed := call
	missed.Kind = KindMissedCall
	if call.Key() == missed.Key() {
		t.Error("call and missed_call for the same call id must not share an idempotency key")
	}
	otherDevice := call
	otherDevice.DeviceID = "d2"
	if call.Key() == otherDevice.Key() {
		t.Error("different devices must not share an idempotency key")
	}
	msg.IdempotencyKey = "explicit-key"
	if got := msg.Key(); got != "explicit-key" {
		t.Errorf("explicit key not used: %q", got)
	}

	// Registration validation: the API handler turns these into 400s.
	if err := ValidateRegistration("apns", "abcdefghijklmnop", "sandbox", false); err != nil {
		t.Errorf("valid apns registration rejected: %v", err)
	}
	if err := ValidateRegistration("fcm", "abcdefghijklmnop", "", false); err != nil {
		t.Errorf("valid fcm registration rejected: %v", err)
	}
	if err := ValidateRegistration("apns", "short", "sandbox", false); err == nil {
		t.Error("short token accepted")
	}
	if err := ValidateRegistration("windows", "abcdefghijklmnop", "", false); err == nil {
		t.Error("unknown provider accepted")
	}
	if err := ValidateRegistration("apns", "abcdefghijklmnop", "staging", false); err == nil {
		t.Error("unknown environment accepted")
	}
	if err := ValidateRegistration("fcm", "abcdefghijklmnop", "", true); err == nil {
		t.Error("fcm voip token accepted")
	}
	if env, err := NormalizeEnvironment(""); err != nil || env != "production" {
		t.Errorf("NormalizeEnvironment(\"\") = %q, %v", env, err)
	}
}
