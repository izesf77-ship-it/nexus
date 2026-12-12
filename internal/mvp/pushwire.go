package mvp

import (
	"context"

	"github.com/nexusgram/nexus/internal/push"
)

// SetPush attaches the optional push dispatcher. It is deliberately a setter:
// the MVP tests construct Server without APNs/FCM configuration and must keep
// working without a provider.
func (s *Server) SetPush(service *push.Service) {
	s.push = service
}

// notifyMessagePush runs out-of-band: APNs/FCM latency must never block the
// sender's HTTP response. Duplicate replays do not notify twice because the
// queue has an idempotency key per message.
func (s *Server) notifyMessagePush(chatID, messageID, senderDeviceID string) {
	if s.push == nil {
		return
	}
	go s.push.NotifyChatMessage(context.Background(), chatID, messageID, senderDeviceID)
}

func (s *Server) notifyCallPush(chatID, callID string, participantUserIDs []string) {
	if s.push == nil {
		return
	}
	go s.push.NotifyCall(context.Background(), push.KindCall, chatID, callID, participantUserIDs)
}

func (s *Server) notifyMissedCallPush(chatID, callID string, participantUserIDs []string) {
	if s.push == nil {
		return
	}
	go s.push.NotifyCall(context.Background(), push.KindMissedCall, chatID, callID, participantUserIDs)
}
