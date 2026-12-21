import XCTest
@testable import Nexus

final class ChatPreviewHistoryTests: XCTestCase {
    private func message(_ number: Int, chat: String = "chat") -> ChatMessage {
        ChatMessage(id: String(number), chatId: chat, seq: Int64(number),
                    senderId: "peer", text: "Test", createdAt: Date(), status: .sent)
    }

    func testColdStartReadsOnlyLastTwentyForRequestedChat() {
        let saved = (1...25).map { message($0) } + [message(26, chat: "other")]
        let preview = ChatPreviewHistory.latest(chatID: "chat", live: nil, cached: saved)
        XCTAssertEqual(preview.map { $0.seq }, (6...25).map { Int64($0) })
    }

    func testLiveStateWinsEvenAfterClearingHistory() {
        let saved = [message(1)]
        XCTAssertEqual(ChatPreviewHistory.latest(chatID: "chat", live: [message(2)], cached: saved).first?.seq, 2)
        XCTAssertTrue(ChatPreviewHistory.latest(chatID: "chat", live: [], cached: saved).isEmpty)
    }
}
