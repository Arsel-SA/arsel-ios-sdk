import Foundation

/// How a queued request proves who it is. Resolved at drain time, never baked into
/// the body: a request enqueued before registration completes still authenticates,
/// and a rotated secret is never replayed from disk.
enum QueuedKind: String, Codable {
    /// `POST /v1/events/send`, `Authorization: Bearer pub_…`. Batchable.
    case event
    /// `POST …/push/engagements`, `X-Arsel-Device-Auth`. Batchable; body is ONE engagement —
    /// the drain wraps consecutive runs into the `{installationId, events}` envelope.
    case engagement
    /// `POST …/push/subscriptions`. Unauthenticated — it is the call that mints the secret.
    case register
    /// `POST …/push/subscriptions/state`, `X-Arsel-Device-Auth`.
    case state
    /// `POST …/push/subscriptions/unsubscribe`, `X-Arsel-Device-Auth`.
    case unsubscribe
    /// `POST …/in-app/events`, `X-Arsel-Device-Auth`. Batchable; body is ONE beacon —
    /// the drain wraps consecutive runs into the `{installationId, events}` envelope,
    /// exactly as it does for engagements.
    case inAppEvent
}

/// A pending backend call, persisted until delivered.
struct QueuedRequest: Codable {
    /// UUID minted at enqueue and persisted — for events it doubles as the
    /// `Idempotency-Key`, identical across every retry, closing the duplicate
    /// window between a server 2xx and the dequeue that never happened.
    let id: String
    let kind: QueuedKind
    /// JSON object, already fully built. Identifiers were resolved at enqueue time
    /// so a later `reset()` cannot rewrite history.
    let body: String
    /// A newer request with the same key evicts the queued older one (register/state):
    /// only the latest snapshot of a device is worth sending. Nil for events and
    /// engagements — every one is its own fact.
    let dedupeKey: String?
    /// ENQUEUE time, never the event's own timestamp: the drain's age cap measures
    /// queue residence, and a backdated `session_end` would otherwise arrive
    /// pre-expired. (This exact conflation was a shipped bug in the Android SDK.)
    var createdAtMs: Int64
    /// Written to `lastRegisteredFingerprint` only when the drain sees a confirmed
    /// 2xx — committing at enqueue would leave the SDK believing it had registered
    /// after a request that never reached the server.
    var commitFingerprint: String? = nil
    /// Opt-outs only: the anonymous id of who asked. An opt-out changes the contact the server has this
    /// device on. Nil when an earlier version queued it.
    var person: String? = nil
}

/// Durable FIFO of pending requests: one JSON file, rewritten atomically on every
/// change. The volume ceiling is user-generated events on one device — file-sized,
/// not database-sized.
final class RequestQueue {
    /// Bound on total queued requests; beyond it the oldest are dropped. Protects
    /// the host's disk from an SDK bug or an endless offline stretch.
    static let maxDepth = 5_000

    private let fileURL: URL
    private var items: [QueuedRequest]
    private let log: ArselLog
    private let maxDepth: Int

    init(directory: URL, log: ArselLog, maxDepth: Int = RequestQueue.maxDepth) {
        self.fileURL = directory.appendingPathComponent("queue.json")
        self.log = log
        self.maxDepth = maxDepth
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([Readable].self, from: data) {
            self.items = decoded.compactMap(\.request)
        } else {
            self.items = []
        }
    }

    /// A request this version cannot read, left by a newer one, costs that request and not the queue.
    private struct Readable: Decodable {
        let request: QueuedRequest?
        init(from decoder: Decoder) throws { request = try? QueuedRequest(from: decoder) }
    }

    var count: Int { items.count }

    func snapshot() -> [QueuedRequest] { items }

    func enqueue(_ request: QueuedRequest) {
        // The same registration again keeps the wait of the one the server refused, and starts its seven
        // days over: it must not run out while it is still wanted.
        if request.kind == .register, let fingerprint = request.commitFingerprint,
           let same = items.firstIndex(where: { $0.kind == .register && $0.commitFingerprint == fingerprint }) {
            items[same].createdAtMs = request.createdAtMs
            persist()
            return
        }
        if let key = request.dedupeKey {
            // The opt-out of somebody who logged out since is not replaced by the next one's.
            items.removeAll { $0.dedupeKey == key && $0.person == request.person }
        }
        items.append(request)
        if items.count > maxDepth {
            log.w("request queue exceeded \(maxDepth) — dropping oldest")
            // Never an opt-out: it can wait here for long, and lost it would leave the device subscribed.
            var excess = items.count - maxDepth
            items.removeAll {
                guard excess > 0, $0.kind != .unsubscribe else { return false }
                excess -= 1
                return true
            }
        }
        persist()
    }

    func remove(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        items.removeAll { ids.contains($0.id) }
        persist()
    }

    private func persist() {
        do {
            let data = try JSONEncoder().encode(items)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            log.e("could not persist request queue: \(error)")
        }
    }
}

/// The queue drain's "give up" rule, kept pure so it can be asserted directly.
/// Without it, a device offline for a fortnight would on reconnect replay a
/// fortnight of stale engagement into the analytics pipeline.
enum DrainPolicy {
    /// Requests older than this are dropped unsent. Well beyond any realistic
    /// offline stretch, short enough that what does arrive is worth bucketing.
    static let maxAgeMs: Int64 = 7 * 24 * 60 * 60 * 1000

    /// An opt-out never runs out of time: dropped, the device would go on receiving pushes.
    static func isExpired(_ request: QueuedRequest, nowMs: Int64) -> Bool {
        request.kind != .unsubscribe && isExpired(createdAtMs: request.createdAtMs, nowMs: nowMs)
    }

    static func isExpired(createdAtMs: Int64, nowMs: Int64) -> Bool {
        nowMs - createdAtMs > maxAgeMs
    }
}
