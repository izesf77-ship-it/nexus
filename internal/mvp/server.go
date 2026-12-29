package mvp

import (
	"encoding/base64"
	"net/http"
	"time"

	"github.com/nexusgram/nexus/internal/session"
)

// maxKeyPackagesPerDevice bounds the one-time KeyPackage pool. A client only
// needs a handful in flight; anything beyond this is either a retry loop or an
// attempt to grow the table.
const maxKeyPackagesPerDevice = 10

// Routes wires the MVP HTTP surface. All endpoints are versioned under /v1.
func (s *Server) Routes() http.Handler {
	mux := http.NewServeMux()

	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
	})
	// Readiness checks PostgreSQL and the version endpoint proves which build
	// is running; both are unauthenticated, like /healthz and /v1/config.
	mux.HandleFunc("GET /readyz", s.Readyz)
	mux.HandleFunc("GET /version", s.Version)

	// auth
	mux.HandleFunc("GET /v1/config", s.ClientConfig)
	mux.HandleFunc("POST /v1/accounts", s.Register)
	mux.HandleFunc("POST /v1/registrations", s.StartRegistration)
	mux.HandleFunc("POST /v1/registrations/{id}/resend", s.ResendRegistration)
	mux.HandleFunc("POST /v1/registrations/{id}/verify", s.VerifyRegistration)
	mux.HandleFunc("GET /v1/registrations/{id}", s.RegistrationStatus)
	mux.HandleFunc("POST /v1/attestation/challenge", s.AttestationChallenge)
	mux.HandleFunc("POST /v1/auth/login", s.Login)
	mux.HandleFunc("POST /v1/auth/refresh", s.RefreshSession)
	mux.HandleFunc("POST /v1/auth/logout", s.auth(s.Logout))
	mux.HandleFunc("POST /v1/auth/logout-all", s.auth(s.LogoutAll))

	// recovery escrow: fetch is unauthenticated by design (a new device has no
	// session yet) and rate limited; rotation requires the current key.
	mux.HandleFunc("POST /v1/recovery/fetch", s.FetchEscrow)
	mux.HandleFunc("POST /v1/recovery/rotate", s.auth(s.RotateRecovery))
	mux.HandleFunc("GET /v1/recovery/status", s.auth(s.RecoveryStatus))

	// profile / discovery
	mux.HandleFunc("GET /v1/users/me", s.auth(s.GetMe))
	mux.HandleFunc("PATCH /v1/users/me", s.auth(s.UpdateMe))
	mux.HandleFunc("GET /v1/users/{id}/photos", s.auth(s.ProfilePhotos))
	mux.HandleFunc("POST /v1/users/me/photos", s.auth(s.AddProfilePhoto))
	mux.HandleFunc("PUT /v1/users/me/photos/{photo}/primary", s.auth(s.MakePrimaryPhoto))
	mux.HandleFunc("DELETE /v1/users/me/photos/{photo}", s.auth(s.RemoveProfilePhoto))
	mux.HandleFunc("POST /v1/users/me/avatar", s.auth(s.UploadAvatar))
	mux.HandleFunc("DELETE /v1/users/me/avatar", s.auth(s.DeleteAvatar))
	mux.HandleFunc("GET /v1/me/email", s.auth(s.GetEmail))
	mux.HandleFunc("GET /v1/me/restrictions", s.auth(s.MyRestrictions))
	mux.HandleFunc("GET /v1/system/chat", s.auth(s.GetSystemChat))
	mux.HandleFunc("POST /v1/reports", s.auth(s.CreateReport))
	mux.HandleFunc("POST /v1/appeals", s.auth(s.CreateAppeal))
	mux.HandleFunc("POST /v1/me/email/change", s.auth(s.StartEmailChange))
	mux.HandleFunc("POST /v1/me/email/confirm", s.auth(s.ConfirmEmailChange))
	mux.HandleFunc("POST /v1/me/email/resend", s.auth(s.ResendEmailChange))
	mux.HandleFunc("GET /v1/users/search", s.auth(s.SearchUsers))
	mux.HandleFunc("GET /v1/lookup/username/{username}", s.LookupUsername)
	mux.HandleFunc("GET /v1/users/{id}", s.auth(s.GetUser))
	// Presence is filtered server-side by the target's privacy setting and
	// per-person exceptions; the client never receives a field it may not see.
	mux.HandleFunc("GET /v1/users/{id}/presence", s.auth(s.GetUserPresence))
	mux.HandleFunc("GET /v1/privacy/presence", s.auth(s.GetPresencePrivacy))
	mux.HandleFunc("PUT /v1/privacy/presence", s.auth(s.PutPresencePrivacy))
	mux.HandleFunc("GET /v1/me/appearance", s.auth(s.GetAppearance))
	mux.HandleFunc("PUT /v1/me/appearance", s.auth(s.PutAppearance))

	// devices
	mux.HandleFunc("GET /v1/devices", s.auth(s.ListDevices))
	mux.HandleFunc("PATCH /v1/devices/{id}", s.auth(s.RenameDevice))
	mux.HandleFunc("POST /v1/devices/{id}/revoke", s.auth(s.RevokeDevice))
	mux.HandleFunc("POST /v1/devices/{id}/keypackages", s.auth(s.UploadKeyPackage))
	mux.HandleFunc("GET /v1/devices/{id}/keypackages", s.auth(s.KeyPackageStatus))
	mux.HandleFunc("GET /v1/users/{id}/keypackage", s.auth(s.TakeKeyPackage))
	mux.HandleFunc("PUT /v1/devices/{id}/push-token", s.auth(s.PutPushToken))
	mux.HandleFunc("DELETE /v1/devices/{id}/push-token", s.auth(s.DeletePushToken))

	// sessions
	mux.HandleFunc("GET /v1/sessions", s.auth(s.ListSessions))
	mux.HandleFunc("DELETE /v1/sessions/{id}", s.auth(s.RevokeSession))
	mux.HandleFunc("POST /v1/ws-ticket", s.auth(s.WSTicket))
	// Ticket-authenticated WebSocket upgrade: the access token never appears in
	// a URL, and the ticket is burned on first use.
	mux.HandleFunc("GET /v1/ws", s.WS)
	// Ephemeral presence/typing socket. Separate from the sequenced outbox
	// stream: these frames have no seq, are never stored and expire on their
	// own. Same single-use ticket authentication.
	mux.HandleFunc("GET /v1/ws/presence", s.PresenceWS)

	// chats / messages
	mux.HandleFunc("POST /v1/chats/direct", s.auth(s.CreateDirectChat))
	mux.HandleFunc("POST /v1/chats/saved", s.auth(s.SavedMessages))
	mux.HandleFunc("GET /v1/feed/my-channels", s.auth(s.MyChannels))
	mux.HandleFunc("POST /v1/chats/group", s.auth(s.CreateGroup))
	mux.HandleFunc("GET /v1/chats", s.auth(s.ListChats))
	mux.HandleFunc("PATCH /v1/chats/{id}", s.auth(s.UpdateChat))
	mux.HandleFunc("DELETE /v1/chats/{id}", s.auth(s.DeleteChat))
	mux.HandleFunc("GET /v1/chats/{id}/members", s.auth(s.ChatMembers))
	mux.HandleFunc("POST /v1/chats/{id}/members", s.auth(s.AddChatMember))
	mux.HandleFunc("POST /v1/chats/{id}/members/{user_id}/remove", s.auth(s.RemoveChatMember))
	mux.HandleFunc("GET /v1/chats/{id}/outgoing-timer", s.auth(s.OutgoingTimer))
	mux.HandleFunc("PUT /v1/chats/{id}/outgoing-timer", s.auth(s.OutgoingTimer))
	mux.HandleFunc("GET /v1/chats/{id}/messages", s.auth(s.GetMessages))
	mux.HandleFunc("POST /v1/chats/{id}/messages", s.auth(s.SendMessage))
	mux.HandleFunc("PATCH /v1/chats/{id}/messages/{message_id}", s.auth(s.EditMessage))
	mux.HandleFunc("DELETE /v1/chats/{id}/messages/{message_id}", s.auth(s.DeleteMessage))
	mux.HandleFunc("PUT /v1/chats/{id}/messages/{message_id}/reaction", s.auth(s.SetReaction))
	mux.HandleFunc("DELETE /v1/chats/{id}/messages/{message_id}/reaction", s.auth(s.DeleteReaction))
	mux.HandleFunc("POST /v1/chats/{id}/read", s.auth(s.ReadReceipt))
	mux.HandleFunc("GET /v1/sync", s.auth(s.Sync))
	mux.HandleFunc("POST /v1/sync/ack", s.auth(s.Ack))

	// Calls: 1:1 audio/video. The backend persists metadata and signaling only;
	// media travels through LiveKit. Call events ride the sequenced outbox
	// socket above, so they replay after a reconnect like any other event.
	mux.HandleFunc("POST /v1/chats/{id}/calls", s.auth(s.CreateCall))
	mux.HandleFunc("GET /v1/calls/history", s.auth(s.CallHistory))
	mux.HandleFunc("GET /v1/calls/{id}", s.auth(s.GetCall))
	mux.HandleFunc("POST /v1/calls/{id}/accept", s.auth(s.AcceptCall))
	mux.HandleFunc("POST /v1/calls/{id}/reject", s.auth(s.RejectCall))
	mux.HandleFunc("POST /v1/calls/{id}/cancel", s.auth(s.CancelCall))
	mux.HandleFunc("POST /v1/calls/{id}/end", s.auth(s.EndCall))

	// contacts / blocks
	mux.HandleFunc("GET /v1/contacts", s.auth(s.ListContacts))
	mux.HandleFunc("POST /v1/contacts", s.auth(s.AddContact))
	mux.HandleFunc("DELETE /v1/contacts/{id}", s.auth(s.DeleteContact))
	mux.HandleFunc("POST /v1/blocks/{id}", s.auth(s.BlockUser))
	mux.HandleFunc("DELETE /v1/blocks/{id}", s.auth(s.UnblockUser))

	// NEXUS FEED: public social layer. Every route is authenticated except the
	// media bytes themselves, which are public by definition.
	mux.HandleFunc("GET /v1/feed/for-you", s.auth(s.FeedForYou))
	mux.HandleFunc("GET /v1/feed/following", s.auth(s.FeedFollowing))
	mux.HandleFunc("GET /v1/feed/bookmarks", s.auth(s.FeedBookmarks))
	mux.HandleFunc("POST /v1/feed/posts", s.auth(s.FeedCreatePost))
	mux.HandleFunc("GET /v1/feed/posts/{id}", s.auth(s.FeedPost))
	mux.HandleFunc("PATCH /v1/feed/posts/{id}", s.auth(s.FeedUpdatePost))
	mux.HandleFunc("DELETE /v1/feed/posts/{id}", s.auth(s.FeedDeletePost))
	mux.HandleFunc("POST /v1/feed/posts/{id}/like", s.auth(s.FeedLike))
	mux.HandleFunc("DELETE /v1/feed/posts/{id}/like", s.auth(s.FeedUnlike))
	mux.HandleFunc("POST /v1/feed/posts/{id}/bookmark", s.auth(s.FeedBookmark))
	mux.HandleFunc("DELETE /v1/feed/posts/{id}/bookmark", s.auth(s.FeedUnbookmark))
	mux.HandleFunc("POST /v1/feed/posts/{id}/repost", s.auth(s.FeedRepost))
	mux.HandleFunc("DELETE /v1/feed/posts/{id}/repost", s.auth(s.FeedUnrepost))
	mux.HandleFunc("POST /v1/feed/posts/{id}/pin", s.auth(s.FeedPinPost))
	mux.HandleFunc("DELETE /v1/feed/posts/{id}/pin", s.auth(s.FeedUnpinPost))
	mux.HandleFunc("GET /v1/feed/posts/{id}/comments", s.auth(s.FeedComments))
	mux.HandleFunc("POST /v1/feed/posts/{id}/comments", s.auth(s.FeedCreateComment))
	mux.HandleFunc("GET /v1/feed/users/{id}", s.auth(s.FeedProfile))
	mux.HandleFunc("GET /v1/feed/users/{id}/posts", s.auth(s.FeedUserPosts))
	mux.HandleFunc("GET /v1/feed/users/{id}/followers", s.auth(s.FeedFollowers))
	mux.HandleFunc("GET /v1/feed/users/{id}/following", s.auth(s.FeedFollowingList))
	mux.HandleFunc("POST /v1/feed/users/{id}/follow", s.auth(s.FeedFollowUser))
	mux.HandleFunc("DELETE /v1/feed/users/{id}/follow", s.auth(s.FeedUnfollowUser))
	mux.HandleFunc("GET /v1/feed/search", s.auth(s.FeedSearch))
	mux.HandleFunc("GET /v1/feed/trends", s.auth(s.FeedTrends))
	mux.HandleFunc("GET /v1/feed/hashtags/{tag}", s.auth(s.FeedHashtag))
	mux.HandleFunc("GET /v1/feed/preferences", s.auth(s.FeedPreferences))
	mux.HandleFunc("PUT /v1/feed/preferences", s.auth(s.FeedPutPreferences))
	mux.HandleFunc("POST /v1/feed/feedback", s.auth(s.FeedFeedback))
	mux.HandleFunc("GET /v1/feed/notifications", s.auth(s.FeedNotifications))
	mux.HandleFunc("POST /v1/feed/notifications/read", s.auth(s.FeedReadNotifications))
	mux.HandleFunc("POST /v1/feed/media", s.auth(s.FeedUploadMedia))
	// Public bytes: the id is unguessable, the content is a public post.
	mux.HandleFunc("GET /v1/feed/media/{id}", s.FeedMedia)
	mux.HandleFunc("POST /v1/feed/channels", s.auth(s.FeedCreateChannel))
	mux.HandleFunc("POST /v1/feed/channels/{id}/invite", s.auth(s.ChannelInvite))
	mux.HandleFunc("DELETE /v1/feed/channels/{id}/invite", s.auth(s.ChannelInvite))
	mux.HandleFunc("POST /v1/feed/channel-invites/join", s.auth(s.JoinPrivateChannel))
	mux.HandleFunc("GET /v1/feed/channels/{id}", s.auth(s.FeedChannel))
	mux.HandleFunc("PATCH /v1/feed/channels/{id}", s.auth(s.FeedUpdateChannel))
	mux.HandleFunc("GET /v1/feed/channels/{id}/posts", s.auth(s.FeedChannelPosts))
	mux.HandleFunc("POST /v1/feed/channels/{id}/follow", s.auth(s.FeedFollowChannel))
	mux.HandleFunc("DELETE /v1/feed/channels/{id}/follow", s.auth(s.FeedUnfollowChannel))

	// moderation. Admin routes disappear entirely when NEXUS_ADMIN_TOKEN is
	// unset, which is safer than an open console.
	mux.HandleFunc("GET /v1/admin/reports", s.admin(s.AdminListReports))
	mux.HandleFunc("POST /v1/admin/reports/{id}/resolve", s.admin(s.AdminResolveReport))
	mux.HandleFunc("GET /v1/admin/appeals", s.admin(s.AdminListAppeals))
	mux.HandleFunc("POST /v1/admin/appeals/{id}/resolve", s.admin(s.AdminResolveAppeal))
	mux.HandleFunc("POST /v1/admin/users/{id}/actions", s.admin(s.AdminUserAction))
	mux.HandleFunc("GET /v1/admin/users/{id}/actions", s.admin(s.AdminUserActions))

	// Official announcements. Draft, preview, count, confirm, history — the
	// same account and the same system chat as the security notices.
	mux.HandleFunc("POST /v1/admin/broadcasts", s.admin(s.AdminCreateBroadcast))
	mux.HandleFunc("GET /v1/admin/broadcasts", s.admin(s.AdminListBroadcasts))
	mux.HandleFunc("GET /v1/admin/broadcasts/{id}", s.admin(s.AdminGetBroadcast))
	mux.HandleFunc("POST /v1/admin/broadcasts/{id}/confirm", s.admin(s.AdminConfirmBroadcast))
	mux.HandleFunc("POST /v1/admin/broadcasts/{id}/cancel", s.admin(s.AdminCancelBroadcast))

	// attachments
	mux.HandleFunc("POST /v1/attachments/uploads", s.auth(s.InitUpload))
	mux.HandleFunc("GET /v1/attachments/uploads/{id}", s.auth(s.UploadStatus))
	mux.HandleFunc("PUT /v1/attachments/uploads/{id}/chunks/{index}", s.auth(s.UploadChunk))
	mux.HandleFunc("POST /v1/attachments/uploads/{id}/complete", s.auth(s.CompleteUpload))
	mux.HandleFunc("DELETE /v1/attachments/uploads/{id}", s.auth(s.AbortUpload))
	mux.HandleFunc("GET /v1/attachments/{id}", s.auth(s.DownloadAttachment))

	// Sticker pack sync (UserSavedPacks). The bundle is ciphertext encrypted by
	// the client with a key that only travels inside the MLS envelope; the
	// server holds a capability-token hash and per-user sealed keys.
	mux.HandleFunc("GET /v1/stickers/catalog", s.StickerCatalog)
	mux.HandleFunc("GET /v1/stickers/assets/{digest}", s.StickerAsset)
	mux.HandleFunc("GET /v1/users/me/workspace", s.auth(s.PrivateWorkspace))
	mux.HandleFunc("PUT /v1/users/me/workspace", s.auth(s.PrivateWorkspace))
	mux.HandleFunc("GET /v1/stickers/library", s.auth(s.StickerLibrary))
	mux.HandleFunc("PUT /v1/stickers/library", s.auth(s.StickerLibrary))
	mux.HandleFunc("GET /v1/sticker-packs/saved", s.auth(s.StickerPackListSaved))
	mux.HandleFunc("PUT /v1/sticker-packs/{id}/bundle", s.auth(s.StickerPackUploadBundle))
	mux.HandleFunc("GET /v1/sticker-packs/{id}/bundle", s.auth(s.StickerPackBundle))
	mux.HandleFunc("POST /v1/sticker-packs/{id}/save", s.auth(s.StickerPackSave))
	mux.HandleFunc("DELETE /v1/sticker-packs/{id}/save", s.auth(s.StickerPackRemove))
	mux.HandleFunc("DELETE /v1/sticker-packs/{id}", s.auth(s.StickerPackDelete))

	return mux
}

// ClientConfig is the small public surface a client needs before it draws a
// registration form: whether mail can be delivered, whether a challenge may be
// requested, and whether device attestation is available. It carries no
// secrets and no build identifiers.
func (s *Server) ClientConfig(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"registration": "email_otp",
		"email": map[string]any{
			"configured": s.mailStatus.Configured,
			"provider":   s.mailStatus.Provider,
		},
		"captcha": map[string]any{"enabled": s.captcha.Enabled()},
		"attestation": map[string]any{
			"ios":     s.attestation.Available("ios"),
			"android": s.attestation.Available("android"),
		},
	})
}

// RefreshSession rotates the token pair. No access token required.
func (s *Server) RefreshSession(w http.ResponseWriter, r *http.Request) {
	var req struct {
		RefreshToken string `json:"refresh_token"`
	}
	if err := decodeJSON(r, &req); err != nil || req.RefreshToken == "" {
		writeError(w, http.StatusBadRequest, "invalid_request", "refresh_token is required")
		return
	}
	tokens, err := s.sessions.Refresh(r.Context(), req.RefreshToken)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "refresh_failed", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, tokens)
}

func (s *Server) Logout(w http.ResponseWriter, r *http.Request, c session.Claims) {
	if err := s.sessions.Revoke(r.Context(), c.SessionID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "logout failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func (s *Server) LogoutAll(w http.ResponseWriter, r *http.Request, c session.Claims) {
	if err := s.sessions.RevokeAll(r.Context(), c.UserID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "logout failed")
		return
	}
	_ = s.EmitSystemEvent(r.Context(), c.UserID, SystemEvent{
		Kind:   EventSecurityChanged,
		Title:  "Все сеансы завершены",
		Body:   "Вы завершили все сеансы аккаунта. На каждом устройстве потребуется войти заново.",
		Action: &SystemAction{Type: "sessions", Label: "Открыть активные сеансы"},
		Dedupe: "logout-all:" + c.SessionID,
	})
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func (s *Server) ListSessions(w http.ResponseWriter, r *http.Request, c session.Claims) {
	list, err := s.sessions.List(r.Context(), c.UserID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, list)
}

func (s *Server) RevokeSession(w http.ResponseWriter, r *http.Request, c session.Claims) {
	id := r.PathValue("id")
	var owner string
	if err := s.pool.QueryRow(r.Context(), `SELECT user_id FROM sessions WHERE id = $1`, id).Scan(&owner); err != nil || owner != c.UserID {
		writeError(w, http.StatusNotFound, "not_found", "session not found")
		return
	}
	if err := s.sessions.Revoke(r.Context(), id); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	var deviceName string
	_ = s.pool.QueryRow(r.Context(), `
		SELECT d.name FROM sessions s JOIN devices d ON d.id = s.device_id WHERE s.id = $1`, id).
		Scan(&deviceName)
	s.notifySessionsRevoked(r.Context(), c.UserID, s.userEmail(r.Context(), c.UserID),
		deviceName, EventSessionEnded, id)
	writeJSON(w, http.StatusOK, map[string]string{"status": "revoked"})
}

func (s *Server) WSTicket(w http.ResponseWriter, r *http.Request, c session.Claims) {
	ticket, err := s.sessions.IssueWSTicket(r.Context(), c.SessionID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not issue ticket")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ticket": ticket, "expires_in": 60})
}

// --- key packages ----------------------------------------------------------

func (s *Server) UploadKeyPackage(w http.ResponseWriter, r *http.Request, c session.Claims) {
	deviceID := r.PathValue("id")
	if deviceID != c.DeviceID {
		writeError(w, http.StatusForbidden, "forbidden", "can only publish for the current device")
		return
	}
	var req struct {
		KeyPackage string `json:"key_package"`
		ExpiresAt  string `json:"expires_at"`
	}
	if err := decodeJSON(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	raw, err := base64.StdEncoding.DecodeString(req.KeyPackage)
	if err != nil {
		raw, err = base64.RawURLEncoding.DecodeString(req.KeyPackage)
	}
	if err != nil || len(raw) < 64 || len(raw) > 8192 {
		writeError(w, http.StatusBadRequest, "invalid_keypackage", "key_package must be 64..8192 bytes base64")
		return
	}
	expires := time.Now().Add(30 * 24 * time.Hour)
	if req.ExpiresAt != "" {
		t, err := time.Parse(time.RFC3339, req.ExpiresAt)
		if err != nil || t.Before(time.Now()) || t.After(time.Now().Add(90*24*time.Hour)) {
			writeError(w, http.StatusBadRequest, "invalid_expiry", "expires_at must be RFC3339 within 90 days")
			return
		}
		expires = t
	}
	// KeyPackages are one-time: TakeKeyPackage burns one. Rows that are already
	// consumed or expired are dead weight, and the table previously grew by one
	// row per app launch with nothing ever removing them.
	ctx := r.Context()
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if _, err := tx.Exec(ctx, `
		DELETE FROM device_key_packages
		WHERE device_id = $1 AND (consumed_at IS NOT NULL OR expires_at <= now())`, deviceID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not prune key packages")
		return
	}
	// Keep a bounded number of live packages per device, newest first. The
	// insert below adds one, so trim to cap-1.
	if _, err := tx.Exec(ctx, `
		DELETE FROM device_key_packages WHERE id IN (
			SELECT id FROM device_key_packages
			WHERE device_id = $1
			ORDER BY created_at DESC, id DESC OFFSET $2
		)`, deviceID, maxKeyPackagesPerDevice-1); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not prune key packages")
		return
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO device_key_packages (id, device_id, key_package, expires_at)
		VALUES ($1, $2, $3, $4)`, newULID(), deviceID, raw, expires); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not store key package")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "could not store key package")
		return
	}
	writeJSON(w, http.StatusCreated, map[string]string{"status": "ok"})
}

func (s *Server) KeyPackageStatus(w http.ResponseWriter, r *http.Request, c session.Claims) {
	deviceID := r.PathValue("id")
	if deviceID != c.DeviceID {
		writeError(w, http.StatusForbidden, "forbidden", "device mismatch")
		return
	}
	var available int
	if err := s.pool.QueryRow(r.Context(), `
		SELECT count(*) FROM device_key_packages
		WHERE device_id = $1 AND consumed_at IS NULL AND expires_at > now()`, deviceID).Scan(&available); err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]int{"available": available})
}

// TakeKeyPackage consumes one one-time KeyPackage of the target user.
func (s *Server) TakeKeyPackage(w http.ResponseWriter, r *http.Request, c session.Claims) {
	target := r.PathValue("id")
	if target == c.UserID {
		writeError(w, http.StatusBadRequest, "invalid_request", "cannot take your own key package")
		return
	}
	var id, deviceID string
	var kp []byte
	err := s.pool.QueryRow(r.Context(), `
		UPDATE device_key_packages kp
		SET consumed_at = now()
		WHERE kp.id = (
			SELECT id FROM device_key_packages
			WHERE consumed_at IS NULL AND expires_at > now()
			  AND device_id IN (SELECT id FROM devices WHERE user_id = $1 AND revoked_at IS NULL)
			-- Hand out the freshest package first. A device that was reinstalled
			-- (or whose local MLS state was otherwise reset) can no longer open a
			-- Welcome built from a pre-reset KeyPackage, while the server may
			-- still hold such stale rows. The newest row is the one most likely
			-- to match the private key that currently exists on the device.
			ORDER BY created_at DESC, id DESC LIMIT 1
			FOR UPDATE SKIP LOCKED
		)
		RETURNING id, device_id, key_package`, target).Scan(&id, &deviceID, &kp)
	if isNoRows(err) {
		writeError(w, http.StatusNotFound, "no_keypackage", "no key package available for this user")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{
		"device_id":   deviceID,
		"key_package": base64.StdEncoding.EncodeToString(kp),
	})
}

// --- push tokens -----------------------------------------------------------

func (s *Server) PutPushToken(w http.ResponseWriter, r *http.Request, c session.Claims) {
	deviceID := r.PathValue("id")
	if deviceID != c.DeviceID {
		writeError(w, http.StatusForbidden, "forbidden", "device mismatch")
		return
	}
	var req struct {
		Provider    string `json:"provider"`
		Token       string `json:"token"`
		Environment string `json:"environment"`
		VoIP        bool   `json:"voip"`
	}
	if err := decodeJSON(r, &req); err != nil || (req.Provider != "apns" && req.Provider != "fcm") || len(req.Token) < 16 {
		writeError(w, http.StatusBadRequest, "invalid_request", "provider apns|fcm and token are required")
		return
	}
	if req.Environment == "" {
		req.Environment = "production"
	}
	if req.Environment != "sandbox" && req.Environment != "production" {
		writeError(w, http.StatusBadRequest, "invalid_request", "environment must be sandbox or production")
		return
	}
	var err error
	if req.VoIP {
		// PushKit token is distinct from the alert token; it lives in its own
		// table because push_tokens is keyed by device for UNUserNotification.
		_, err = s.pool.Exec(r.Context(), `
			INSERT INTO push_voip_tokens (device_id, provider, token, environment, updated_at)
			VALUES ($1, $2, $3, $4, now())
			ON CONFLICT (device_id) DO UPDATE SET provider = EXCLUDED.provider,
				token = EXCLUDED.token, environment = EXCLUDED.environment, updated_at = now()`,
			deviceID, req.Provider, req.Token, req.Environment)
	} else {
		_, err = s.pool.Exec(r.Context(), `
			INSERT INTO push_tokens (device_id, provider, token, environment, updated_at)
			VALUES ($1, $2, $3, $4, now())
			ON CONFLICT (device_id) DO UPDATE SET provider = EXCLUDED.provider,
				token = EXCLUDED.token, environment = EXCLUDED.environment, updated_at = now()`,
			deviceID, req.Provider, req.Token, req.Environment)
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal", "storage")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func (s *Server) DeletePushToken(w http.ResponseWriter, r *http.Request, c session.Claims) {
	deviceID := r.PathValue("id")
	if deviceID != c.DeviceID {
		writeError(w, http.StatusForbidden, "forbidden", "device mismatch")
		return
	}
	_, _ = s.pool.Exec(r.Context(), `DELETE FROM push_tokens WHERE device_id = $1`, deviceID)
	_, _ = s.pool.Exec(r.Context(), `DELETE FROM push_voip_tokens WHERE device_id = $1`, deviceID)
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}
