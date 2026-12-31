import Foundation

/// Reads the server's cards. A card that cannot be read, or of a type this version does not know, costs
/// only itself.
enum InboxCards {
    /// The card types this version can show. The server leaves others out of the list and the count.
    static let types = ["basic"]

    static func parse(_ json: String) -> [ArselInboxCard] {
        let list = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [Any] ?? []
        return list.compactMap { ($0 as? [String: Any]).flatMap(card) }
    }

    private static func card(_ json: [String: Any]) -> ArselInboxCard? {
        guard let id = text(json["id"]), let type = text(json["type"]), types.contains(type),
              let content = json["content"] as? [String: Any], let title = text(content["title"]),
              let deliveredAt = date(json["deliveredAt"]) else { return nil }
        let isClicked = text(json["clickedAt"]) != nil
        let isRead = isClicked || text(json["readAt"]) != nil
        return ArselInboxCard(
            id: id,
            campaignId: text(json["campaignId"]),
            type: type,
            title: title,
            body: text(content["body"]) ?? "",
            imageUrl: text(content["image"]),
            buttons: (content["buttons"] as? [Any] ?? []).compactMap { ($0 as? [String: Any]).flatMap(button) },
            data: (json["data"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String },
            category: text(json["category"]),
            isPinned: json["pinned"] as? Bool ?? false,
            deliveredAt: deliveredAt,
            expiresAt: date(json["expiresAt"]),
            isRead: isRead,
            isClicked: isClicked,
            isViewed: isRead || text(json["viewedAt"]) != nil)
    }

    private static func button(_ json: [String: Any]) -> ArselInboxButton? {
        guard let id = text(json["id"]), let label = text(json["label"]) else { return nil }
        let action = text(json["action"]) ?? ""
        let isKnown = [ArselInboxButton.actionDeepLink, ArselInboxButton.actionUrl].contains(action)
        return ArselInboxButton(
            id: id, label: label, action: isKnown ? action : ArselInboxButton.actionNone, value: text(json["value"]))
    }

    private static func text(_ value: Any?) -> String? {
        (value as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func date(_ value: Any?) -> Date? {
        InAppParser.millis(from: value as? String).map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }
}
