package delivery

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"sync"
	"time"

	"github.com/coder/websocket"
)

const writeTimeout = 5 * time.Second

// Hub owns live WebSocket connections. It guarantees that a device receives
// events in seq order and that a repeated event is not written twice.
type Hub struct {
	mu    sync.Mutex
	conns map[string]*wsConn
	log   *slog.Logger
}

func NewHub(log *slog.Logger) *Hub {
	return &Hub{conns: make(map[string]*wsConn), log: log}
}

type wsConn struct {
	deviceID string
	ws       *websocket.Conn

	mu      sync.Mutex
	lastSeq int64
	closed  bool
}

func (h *Hub) register(c *wsConn) {
	h.mu.Lock()
	old := h.conns[c.deviceID]
	h.conns[c.deviceID] = c
	h.mu.Unlock()
	if old != nil {
		old.close(websocket.StatusNormalClosure, "replaced by a newer connection")
	}
}

func (h *Hub) unregister(c *wsConn) {
	h.mu.Lock()
	if h.conns[c.deviceID] == c {
		delete(h.conns, c.deviceID)
	}
	h.mu.Unlock()
}

func (h *Hub) Online(deviceID string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	_, ok := h.conns[deviceID]
	return ok
}

// Send writes one event. It returns ErrOffline when the device has no live
// connection or the write fails; the caller schedules a retry.
func (h *Hub) Send(ctx context.Context, deviceID string, env Envelope) error {
	h.mu.Lock()
	c := h.conns[deviceID]
	h.mu.Unlock()
	if c == nil {
		return ErrOffline
	}

	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return ErrOffline
	}
	if env.Seq <= c.lastSeq {
		// Already written on this connection (sync beat the dispatcher).
		return nil
	}
	frame, err := json.Marshal(serverFrame{Type: "event", Event: &env})
	if err != nil {
		return err
	}
	writeCtx, cancel := context.WithTimeout(ctx, writeTimeout)
	defer cancel()
	if err := c.ws.Write(writeCtx, websocket.MessageText, frame); err != nil {
		c.closed = true
		_ = c.ws.CloseNow()
		return ErrOffline
	}
	c.lastSeq = env.Seq
	return nil
}

// SyncBatch writes recovered events on a freshly accepted connection before it
// is registered for live traffic.
func (h *Hub) SyncBatch(ctx context.Context, c *wsConn, events []Envelope) error {
	for i := range events {
		frame, err := json.Marshal(serverFrame{Type: "event", Event: &events[i]})
		if err != nil {
			return err
		}
		writeCtx, cancel := context.WithTimeout(ctx, writeTimeout)
		err = c.ws.Write(writeCtx, websocket.MessageText, frame)
		cancel()
		if err != nil {
			return err
		}
		c.lastSeq = events[i].Seq
	}
	return nil
}

func (c *wsConn) close(code websocket.StatusCode, reason string) {
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return
	}
	c.closed = true
	c.mu.Unlock()
	_ = c.ws.Close(code, reason)
}

type serverFrame struct {
	Type   string    `json:"type"`
	Event  *Envelope `json:"event,omitempty"`
	Seq    int64     `json:"seq,omitempty"`
	Head   int64     `json:"head_seq,omitempty"`
	Code   string    `json:"code,omitempty"`
	Detail string    `json:"detail,omitempty"`
}

var ErrClosed = errors.New("connection closed")
