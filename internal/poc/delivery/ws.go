package delivery

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"time"

	"github.com/coder/websocket"
)

// ServeWS upgrades the request to a WebSocket and streams this device's outbox
// in seq order, then keeps it live.
//
// Authentication is the caller's job: the MVP server burns a one-time ticket
// and passes the verified claims in. Keeping auth out of this function is what
// lets the same hub serve both the POC bearer-token endpoint and the ticket
// endpoint without duplicating the pump.
func (h *Hub) ServeWS(w http.ResponseWriter, r *http.Request, eng *Engine, claims Claims, sinceSeq int64) {
	if claims.DeviceID == "" {
		http.Error(w, "device is required", http.StatusUnauthorized)
		return
	}

	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		InsecureSkipVerify: true, // mobile clients do not send Origin
		OriginPatterns:     []string{"*"},
	})
	if err != nil {
		h.log.Warn("ws accept", "err", err)
		return
	}
	defer conn.CloseNow()

	c := &wsConn{deviceID: claims.DeviceID, ws: conn}
	ctx := r.Context()

	// Replay whatever the device missed while it was offline. ErrGap means the
	// outbox no longer holds the range: the client must fall back to a full
	// message fetch, which it already does on chat open.
	events, head, err := eng.Sync(ctx, claims, sinceSeq, maxSyncBatch)
	if err != nil && !errors.Is(err, ErrGap) {
		_ = conn.Close(websocket.StatusInternalError, "sync failed")
		return
	}
	if err := h.SyncBatch(ctx, c, events); err != nil {
		return
	}
	// Register before announcing readiness: SyncBatch has already advanced
	// lastSeq past the replayed range, so live events cannot be written out of
	// order, and a client that has seen `ready` is guaranteed to be reachable.
	h.register(c)
	defer h.unregister(c)

	ready, _ := json.Marshal(serverFrame{Type: "ready", Seq: sinceSeq, Head: head})
	if err := conn.Write(ctx, websocket.MessageText, ready); err != nil {
		return
	}

	for {
		_, data, err := conn.Read(ctx)
		if err != nil {
			return
		}
		var frame struct {
			Type string `json:"type"`
			Seq  int64  `json:"seq"`
		}
		if err := json.Unmarshal(data, &frame); err != nil {
			continue
		}
		if frame.Type == "ack" {
			ackCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
			// The real client acknowledges on the socket, not over REST, so
			// this path has to move the delivery marker and tell the sender.
			_, err := eng.AckWithReceipts(ackCtx, claims, frame.Seq)
			cancel()
			if err != nil {
				h.log.Warn("ack", "device", claims.DeviceID, "seq", frame.Seq, "err", err)
			}
		}
	}
}
