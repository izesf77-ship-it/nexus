package delivery

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"strconv"
	"time"

	"github.com/coder/websocket"
)

// API is the POC HTTP surface. Routes live under /poc/v1 so they cannot be
// confused with the Stage 1 skeleton endpoints.
type API struct {
	engine      *Engine
	store       *Store
	hub         *Hub
	secret      []byte
	devMode     bool
	log         *slog.Logger
	dispatcher  *Dispatcher
	maintenance *Maintenance
}

func NewAPI(engine *Engine, hub *Hub, secret []byte, devMode bool, log *slog.Logger) *API {
	return &API{engine: engine, store: engine.Store(), hub: hub, secret: secret, devMode: devMode, log: log}
}

func (a *API) WithDispatcher(d *Dispatcher) *API {
	a.dispatcher = d
	return a
}

func (a *API) WithMaintenance(m *Maintenance) *API {
	a.maintenance = m
	return a
}

func (a *API) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /poc/v1/healthz", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{"status": "ok"})
	})
	mux.HandleFunc("POST /poc/v1/chats/{chat_id}/messages", a.auth(a.handleSend))
	mux.HandleFunc("GET /poc/v1/sync", a.auth(a.handleSync))
	mux.HandleFunc("GET /poc/v1/ws", a.handleWS) // token comes from the query string
	mux.HandleFunc("POST /poc/v1/dev/seed", a.handleSeed)
	mux.HandleFunc("POST /poc/v1/dev/devices", a.handleDevDevice)
	mux.HandleFunc("GET /poc/v1/dev/metrics", a.handleMetrics)
	mux.HandleFunc("GET /poc/v1/dev/outbox/{device_id}", a.handleOutboxDiag)
	mux.HandleFunc("POST /poc/v1/dev/maintenance/run", a.handleMaintenance)
	return mux
}

func (a *API) authenticate(r *http.Request) (Claims, error) {
	token, ok := NormalizeToken(r.Header.Get("Authorization"))
	if !ok {
		token = r.URL.Query().Get("token")
	}
	if token == "" {
		return Claims{}, ErrUnauthorized
	}
	claims, err := ParseToken(a.secret, token)
	if err != nil {
		return Claims{}, err
	}
	if headerDevice := r.Header.Get("X-Device-Id"); headerDevice != "" && headerDevice != claims.DeviceID {
		return Claims{}, ErrUnauthorized
	}
	// The token must still resolve to a live device (revocation check).
	stored, err := a.store.Authenticate(r.Context(), TokenHash(token))
	if err != nil {
		return Claims{}, err
	}
	if stored.DeviceID != claims.DeviceID || stored.UserID != claims.UserID {
		return Claims{}, ErrUnauthorized
	}
	return claims, nil
}

func (a *API) auth(next func(http.ResponseWriter, *http.Request, Claims)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		claims, err := a.authenticate(r)
		if err != nil {
			writeProblem(w, http.StatusUnauthorized, "unauthorized", "invalid or expired token")
			return
		}
		next(w, r, claims)
	}
}

func (a *API) handleSend(w http.ResponseWriter, r *http.Request, claims Claims) {
	var req SendRequest
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil {
		writeProblem(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	res, err := a.engine.Send(r.Context(), claims, r.PathValue("chat_id"), req)
	switch {
	case errors.Is(err, ErrValidation):
		writeProblem(w, http.StatusBadRequest, "invalid_request", err.Error())
	case errors.Is(err, ErrForbidden):
		writeProblem(w, http.StatusForbidden, "forbidden", "not a member of this chat")
	case errors.Is(err, ErrChatDeleted):
		writeProblem(w, http.StatusNotFound, "not_found", "chat not found")
	case err != nil:
		a.log.Error("send", "err", err)
		writeProblem(w, http.StatusInternalServerError, "internal", "could not persist message")
	default:
		status := http.StatusCreated
		if res.Duplicate {
			status = http.StatusOK
		}
		writeJSON(w, status, res)
	}
}

func (a *API) handleSync(w http.ResponseWriter, r *http.Request, claims Claims) {
	since, _ := strconv.ParseInt(r.URL.Query().Get("since_seq"), 10, 64)
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	events, head, err := a.engine.Sync(r.Context(), claims, since, limit)
	if errors.Is(err, ErrGap) {
		writeJSON(w, http.StatusConflict, map[string]any{
			"code": "sync_gap", "snapshot_required": true, "head_seq": head,
		})
		return
	}
	if err != nil {
		writeProblem(w, http.StatusInternalServerError, "internal", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"events": events, "head_seq": head, "has_more": len(events) == maxSyncBatch,
	})
}

func (a *API) handleWS(w http.ResponseWriter, r *http.Request) {
	claims, err := a.authenticate(r)
	if err != nil {
		writeProblem(w, http.StatusUnauthorized, "unauthorized", "invalid token")
		return
	}
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		InsecureSkipVerify: true, // POC: mobile clients do not send Origin
		OriginPatterns:     []string{"*"},
	})
	if err != nil {
		a.log.Warn("ws accept", "err", err)
		return
	}
	defer conn.CloseNow()

	c := &wsConn{deviceID: claims.DeviceID, ws: conn}
	ctx := r.Context()

	since, _ := strconv.ParseInt(r.URL.Query().Get("since_seq"), 10, 64)
	events, head, err := a.engine.Sync(ctx, claims, since, maxSyncBatch)
	if err != nil && !errors.Is(err, ErrGap) {
		_ = conn.Close(websocket.StatusInternalError, "sync failed")
		return
	}
	if err := a.hub.SyncBatch(ctx, c, events); err != nil {
		return
	}
	ready, _ := json.Marshal(serverFrame{Type: "ready", Seq: since, Head: head})
	if err := conn.Write(ctx, websocket.MessageText, ready); err != nil {
		return
	}
	a.hub.register(c)
	defer a.hub.unregister(c)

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
			// AckWithReceipts, not Ack: the durable cursor and the sender's
			// delivery receipt are one transaction. The MVP socket already
			// uses it; the POC server used to persist only the cursor.
			_, err := a.engine.AckWithReceipts(ackCtx, claims, frame.Seq)
			cancel()
			if err != nil {
				a.log.Warn("ack", "device", claims.DeviceID, "seq", frame.Seq, "err", err)
			}
		}
	}
}

// handleSeed is a development-only helper so the load harness and manual demos
// can create accounts without the Stage 2 auth module.
func (a *API) handleSeed(w http.ResponseWriter, r *http.Request) {
	if !a.devMode {
		writeProblem(w, http.StatusNotFound, "not_found", "seed disabled")
		return
	}
	alice, bob, chatID, err := SeedChat(r.Context(), a.store, a.secret)
	if err != nil {
		writeProblem(w, http.StatusInternalServerError, "internal", err.Error())
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"alice": alice, "bob": bob, "chat_id": chatID})
}

// handleDevDevice creates an extra device for an existing user.
func (a *API) handleDevDevice(w http.ResponseWriter, r *http.Request) {
	if !a.devMode {
		writeProblem(w, http.StatusNotFound, "not_found", "dev endpoints disabled")
		return
	}
	var req struct {
		UserID   string `json:"user_id"`
		Platform string `json:"platform"`
		Name     string `json:"name"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<16)).Decode(&req); err != nil {
		writeProblem(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	dev, err := NewDevice(r.Context(), a.store, a.secret, req.UserID, req.Platform, req.Name)
	if err != nil {
		writeProblem(w, http.StatusInternalServerError, "internal", err.Error())
		return
	}
	writeJSON(w, http.StatusCreated, dev)
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeProblem(w http.ResponseWriter, status int, code, detail string) {
	w.Header().Set("Content-Type", "application/problem+json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]any{
		"type":   "https://docs.nexus.chat/errors/" + code,
		"title":  http.StatusText(status),
		"status": status,
		"code":   code,
		"detail": detail,
	})
}
