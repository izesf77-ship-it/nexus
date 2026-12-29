//
//  AndroidMediaEventRouter.swift
//  NexusAndroid
//
//  One consumer for Kotlin MediaBridge events. Previously every picker and
//  the recorder drained the same global queue; a stale poller could steal and
//  discard a later document/videoNote result, which made the UI wait for a
//  result that had already arrived. This router keeps events until a waiter
//  that actually expects their kind consumes them and replaces a waiter from
//  the same channel (repeat recording/picking) instead of piling up stale
//  pollers.
//

import Foundation

#if os(Android)
@MainActor
final class AndroidMediaEventRouter {
    static let shared = AndroidMediaEventRouter()

    private struct Waiter {
        let channel: String
        let kinds: Set<String>
        let handler: ([AndroidMediaEvent]) -> Bool
        let deadline: Date
    }

    private var waiters: [Waiter] = []
    private var pending: [AndroidMediaEvent] = []
    private var pump: Task<Void, Never>?

    private init() {}

    func register(channel: String, kinds: Set<String>, seconds: Double,
                  handler: @escaping ([AndroidMediaEvent]) -> Bool) {
        // A new recording/picker replaces the old one for that channel. An old
        // closure must never consume an event meant for the new request.
        waiters.removeAll { $0.channel == channel }
        waiters.append(Waiter(channel: channel, kinds: kinds, handler: handler,
                              deadline: Date().addingTimeInterval(seconds)))
        if pump == nil { startPump() }
    }

    func cancel(channel: String) {
        waiters.removeAll { $0.channel == channel }
    }

    private func startPump() {
        pump = Task { @MainActor [weak self] in
            guard let self else { return }
            while !self.waiters.isEmpty {
                let now = Date()
                let expired = self.waiters.filter { $0.deadline <= now }
                self.waiters.removeAll { $0.deadline <= now }
                for waiter in expired where waiter.channel == "screen-lock" || waiter.channel == "local-translation" {
                    _ = waiter.handler([])
                }
                let incoming = AndroidBridge.drainEvents()
                if !incoming.isEmpty {
                    self.pending.append(contentsOf: incoming)
                    if self.pending.count > 64 {
                        self.pending.removeFirst(self.pending.count - 64)
                    }
                }
                self.deliver()
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            self.pump = nil
        }
    }

    private func deliver() {
        var waiterIndex = 0
        while waiterIndex < waiters.count {
            let waiter = waiters[waiterIndex]
            let matching = pending.filter { waiter.kinds.contains($0.kind) }
            if matching.isEmpty {
                waiterIndex += 1
                continue
            }
            pending.removeAll { waiter.kinds.contains($0.kind) }
            if waiter.handler(matching) {
                waiters.remove(at: waiterIndex)
            } else {
                // The handler explicitly did not consume; keep for a later
                // waiter instead of silently dropping a real result.
                pending.append(contentsOf: matching)
                waiterIndex += 1
            }
        }
    }
}
#endif
