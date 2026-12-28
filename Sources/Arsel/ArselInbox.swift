import Foundation

/// The saved message cards of whoever uses this phone. Your app draws them.
///
/// Every call returns at once and works offline: the last list stays on the phone, and what the user did
/// to a card is sent when there is a connection. Safe from any thread. Before `Arsel.initialize()` the inbox
/// is empty and calls do nothing, but a listener added then hears of the list once there is one.
public final class ArselInbox: @unchecked Sendable {
    private typealias Started = (engine: InboxEngine, refresh: (@escaping (Bool) -> Void) -> Void)

    private let lock = NSLock()
    private var started: Started?
    private var earlyListeners: [ArselInboxListener] = []

    init() {}

    /// `Arsel.initialize()` was called.
    func start(engine: InboxEngine, refresh: @escaping (@escaping (Bool) -> Void) -> Void) {
        locked {
            started = (engine, refresh)
            earlyListeners.forEach(engine.addListener)
            earlyListeners = []
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private var engine: InboxEngine? { locked { started?.engine } }

    /// The list and the unread count as they are on this phone now. Never waits for the network.
    public var snapshot: ArselInboxSnapshot { engine?.snapshot() ?? .empty }

    /// Ask the server for the list now, for example on pull to refresh. The SDK also asks when the app
    /// comes to the foreground and after a login.
    ///
    /// - Returns: false when there was no answer. The list on the phone stays as it was.
    @discardableResult
    public func refresh() async -> Bool {
        guard let request = locked({ started?.refresh }) else { return false }
        return await withCheckedContinuation { continuation in
            request { continuation.resume(returning: $0) }
        }
    }

    /// The card is on the screen. Only your app knows, because it draws the card.
    public func markViewed(_ cardId: String) { engine?.act(.viewed, on: cardId) }

    public func markRead(_ cardId: String) { engine?.act(.read, on: cardId) }

    /// The card or its button was tapped. Also marks it read. Opening the link is up to your app.
    public func markClicked(_ cardId: String, buttonId: String? = nil) {
        engine?.act(.clicked, on: cardId, buttonId: buttonId)
    }

    /// Removes the card from the list for good.
    public func delete(_ cardId: String) { engine?.act(.deleted, on: cardId) }

    /// Runs on the main thread: once when it is added, then when a card changes and when the first list has
    /// loaded, until `removeListener(_:)`. A refresh that brings nothing new is not a change.
    @discardableResult
    public func addListener(
        _ onInboxChanged: @escaping @MainActor (ArselInboxSnapshot) -> Void
    ) -> ArselInboxListener {
        let listener = ArselInboxListener(onInboxChanged)
        locked {
            if let started { started.engine.addListener(listener) } else { earlyListeners.append(listener) }
        }
        return listener
    }

    public func removeListener(_ listener: ArselInboxListener) {
        locked {
            earlyListeners.removeAll { $0 === listener }
            started?.engine.removeListener(listener)
        }
    }
}

/// What `addListener` returns, to remove the listener with.
public final class ArselInboxListener: @unchecked Sendable {
    let onInboxChanged: @MainActor (ArselInboxSnapshot) -> Void
    /// Main thread only.
    var last: ArselInboxSnapshot?

    init(_ onInboxChanged: @escaping @MainActor (ArselInboxSnapshot) -> Void) {
        self.onInboxChanged = onInboxChanged
    }
}

public struct ArselInboxSnapshot: Sendable, Equatable {
    /// In the server's order, without expired or deleted cards.
    public let cards: [ArselInboxCard]
    /// How many of `cards` are unread.
    public let unreadCount: Int
    /// Nil until the first list arrives, which tells "empty" from "not loaded yet".
    public let lastUpdatedAt: Date?

    /// The time of the last refresh alone is no change.
    func looksLike(_ other: ArselInboxSnapshot?) -> Bool {
        cards == other?.cards && (lastUpdatedAt == nil) == (other?.lastUpdatedAt == nil)
    }

    static let empty = ArselInboxSnapshot(cards: [], unreadCount: 0, lastUpdatedAt: nil)
}

public struct ArselInboxCard: Sendable, Equatable, Identifiable {
    /// This card on this phone. The same card has another ID on the person's next phone.
    public let id: String
    /// The campaign the card came from, the same on every phone. Nil when the server did not say.
    public let campaignId: String?
    public let type: String
    public let title: String
    public let body: String
    public let imageUrl: String?
    public let buttons: [ArselInboxButton]
    public let data: [String: String]
    public let category: String?
    public let isPinned: Bool
    public let deliveredAt: Date
    public let expiresAt: Date?
    public internal(set) var isRead: Bool
    public internal(set) var isClicked: Bool
    var isViewed: Bool
}

public struct ArselInboxButton: Sendable, Equatable, Identifiable {
    public static let actionDeepLink = "deep_link"
    public static let actionUrl = "url"
    public static let actionNone = "none"

    public let id: String
    public let label: String
    /// `deep_link`, `url` or `none`. An action this version does not know is `none`: do nothing.
    public let action: String
    /// The link to open.
    public let value: String?
}
