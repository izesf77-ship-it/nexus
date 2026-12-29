package mvp

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"time"

	"github.com/nexusgram/nexus/internal/abuse"
	"github.com/nexusgram/nexus/internal/session"
)

type workspaceSnapshot struct {
	Revision int64  `json:"revision"`
	Blob     []byte `json:"blob"`
}

// PrivateWorkspace stores a single ciphertext per authenticated account.
// The header is a format check only. Clients authenticate the revision and owner.
func (s *Server) PrivateWorkspace(w http.ResponseWriter, r *http.Request, c session.Claims) {
	w.Header().Set("Cache-Control", "private, no-store")
	var doc workspaceSnapshot
	var err error
	if r.Method == http.MethodPut {
		dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 710000))
		dec.DisallowUnknownFields()
		if dec.Decode(&doc) != nil || dec.Decode(new(any)) != io.EOF || doc.Revision < 0 || len(doc.Blob) < 34 || len(doc.Blob) > 524288 || !bytes.HasPrefix(doc.Blob, []byte("NXSV01")) {
			writeError(w, 400, "invalid_workspace", "sealed document required")
			return
		}
		if d, e := s.abuse.Consume(r.Context(), abuse.User(c.UserID), abuse.Rule{Name: "workspace:hour", Window: time.Hour, Limit: 240}); e != nil {
			writeError(w, 500, "internal", "storage")
			return
		} else if !d.Allowed {
			writeLimit(w, d, "too many workspace updates")
			return
		}
		// A stale device cannot overwrite a newer snapshot, including first insert.
		if doc.Revision == 0 {
			err = s.pool.QueryRow(r.Context(), "INSERT INTO nexus_private_workspace(user_id,revision,sealed) VALUES ($1,1,$2) ON CONFLICT DO NOTHING RETURNING revision", c.UserID, doc.Blob).Scan(&doc.Revision)
		} else {
			err = s.pool.QueryRow(r.Context(), "UPDATE nexus_private_workspace SET sealed=$2,revision=revision+1 WHERE user_id=$1 AND revision=$3 RETURNING revision", c.UserID, doc.Blob, doc.Revision).Scan(&doc.Revision)
		}
		if isNoRows(err) {
			writeError(w, 409, "workspace_conflict", "reload snapshot")
			return
		}
	} else {
		err = s.pool.QueryRow(r.Context(), "SELECT revision,sealed FROM nexus_private_workspace WHERE user_id=$1", c.UserID).Scan(&doc.Revision, &doc.Blob)
		if isNoRows(err) {
			err = nil
			doc.Blob = []byte{}
		}
	}
	if err != nil {
		writeError(w, 500, "internal", "storage")
		return
	}
	writeJSON(w, 200, doc)
}
