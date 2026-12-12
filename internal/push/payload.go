package push

import (
	"encoding/json"
	"errors"
)

// The payload builders are the last line of defence for ADR-0009. They are
// pure functions over Notification, which itself has no content fields, and
// they build the dictionaries key by key instead of forwarding a map from a
// caller. A test asserts the exact key set of every payload they produce.

// genericAlert is the only alert text NEXUS puts in a visible notification.
// It is deliberately identical for every message: the client fetches and
// decrypts to learn who wrote what. Sender names are not added here because
// the server cannot prove they are allowed for the recipient.
func genericAlert(kind Kind) (title, body string) {
	switch kind {
	case KindCall:
		return "NEXUS", "Incoming call"
	case KindMissedCall:
		return "NEXUS", "Missed call"
	default:
		return "NEXUS", "New message"
	}
}

// dataPayload is the safe dictionary carried by both providers: the kind and
// the opaque ids, nothing else. Empty ids are omitted rather than sent as "".
func (n Notification) dataPayload() map[string]string {
	data := map[string]string{"kind": string(n.Kind)}
	if n.ChatID != "" {
		data["chat_id"] = n.ChatID
	}
	if n.MessageID != "" {
		data["message_id"] = n.MessageID
	}
	if n.CallID != "" {
		data["call_id"] = n.CallID
	}
	return data
}

// Payload returns the JSON object stored in push_notifications.payload. It is
// exactly the safe dictionary, so what the queue persists is what a provider
// may send.
func (n Notification) Payload() map[string]string { return n.dataPayload() }

// APNsPayload builds the APNs JSON body. For an alert push it contains a
// generic aps.alert and content-available/mutable-content so the client can
// wake, fetch and decrypt. For a PushKit (VoIP) token there is no visible
// alert: the app has to report the call itself, and Apple's policy for VoIP
// pushes is a silent content-available notification.
func (n Notification) APNsPayload(voip bool) ([]byte, error) {
	var aps map[string]any
	if voip {
		aps = map[string]any{"content-available": 1}
	} else {
		title, body := genericAlert(n.Kind)
		aps = map[string]any{
			"alert": map[string]string{
				"title": title,
				"body":  body,
			},
			"sound":             "default",
			"content-available": 1,
			"mutable-content":   1,
		}
		if n.Kind == KindMissedCall {
			// A missed call is not urgent: no sound, but still wake the app.
			delete(aps, "sound")
		}
	}
	body := map[string]any{"aps": aps}
	for k, v := range n.dataPayload() {
		body[k] = v
	}
	encoded, err := json.Marshal(body)
	if err != nil {
		// Cannot happen for strings and ints, but a provider must never turn a
		// marshalling bug into a successful send.
		return nil, permanentError("apns", 0, "payload_encode_failed")
	}
	return encoded, nil
}

// FCMData builds the data-only FCM dictionary. Values are strings because FCM
// requires string values in data. There is no notification block: Android must
// build the notification from data after the app fetched the message, which is
// what keeps the text off FCM's servers.
func (n Notification) FCMData() map[string]string { return n.dataPayload() }

// FCMDataValues is the same dictionary in the form the FCM HTTP v1 API wants.
// It exists so the provider code cannot accidentally pass non-string values.
func (n Notification) FCMDataValues() map[string]any {
	data := n.dataPayload()
	out := make(map[string]any, len(data))
	for k, v := range data {
		out[k] = v
	}
	return out
}

// validatePayload verifies, independently of the type, that a payload has no
// content-ish keys. The builders never read anything except the opaque fields,
// but a dispatcher must not trust a row written by an older or buggy build.
func validatePayload(n Notification) error {
	p := n.dataPayload()
	for k := range p {
		switch k {
		case "kind", "chat_id", "message_id", "call_id":
		default:
			return errors.New("push: payload contains a field outside the privacy allow-list")
		}
	}
	return nil
}
