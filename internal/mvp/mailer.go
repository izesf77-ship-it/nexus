package mvp

import (
	"context"
	"log/slog"
	"time"

	"github.com/nexusgram/nexus/internal/email"
)

// Security letters are queued, not sent on the request's goroutine.
//
// A login must not wait for an SMTP handshake, and a provider outage must not
// turn into a failed sign-in. The queue is deliberately small and lossy under
// extreme load: a security letter that could not be queued is logged, and the
// same event is still visible in the app's NEXUS chat, which is the primary
// channel. Nothing about the code, the address or the password is logged.

const mailQueueSize = 64

// queueMail enqueues one letter. When Config.SyncMail is set (tests) it sends
// immediately so assertions do not race a worker.
func (s *Server) queueMail(msg email.Message) {
	if !s.mailStatus.Configured || msg.To == "" {
		return
	}
	if s.syncMail {
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		if err := s.sendMail(ctx, msg); err != nil {
			slog.Warn("security letter not delivered", "kind", msg.Kind, "code", deliveryCode(err))
		}
		return
	}
	select {
	case s.mailCh <- msg:
	default:
		slog.Warn("security letter queue is full, dropping one", "kind", msg.Kind)
	}
}

// RunMailer drains the queue until the process stops.
func (s *Server) RunMailer(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case msg := <-s.mailCh:
			sendCtx, cancel := context.WithTimeout(ctx, 25*time.Second)
			if err := s.sendMail(sendCtx, msg); err != nil {
				slog.Warn("security letter not delivered", "kind", msg.Kind, "code", deliveryCode(err))
			}
			cancel()
		}
	}
}
