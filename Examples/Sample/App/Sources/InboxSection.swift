import SwiftUI
import UIKit
import Arsel

/// The inbox as an integrator draws it: a badge, the cards, and pull to refresh as a button.
struct InboxSection: View {
    @StateObject private var model = InboxModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Inbox (\(model.inbox.unreadCount) unread)").font(.headline)
            Button { model.refresh() } label: { Text("refresh()").frame(maxWidth: .infinity) }
                .buttonStyle(.bordered)
            if model.inbox.cards.isEmpty {
                Text(model.inbox.lastUpdatedAt == nil ? "Not loaded yet" : "No messages")
                    .font(.caption).foregroundColor(.secondary)
            }
            ForEach(model.inbox.cards) { InboxCardView(card: $0) }
        }
        .onAppear { model.refresh() }
    }
}

private final class InboxModel: ObservableObject {
    @Published private(set) var inbox = Arsel.inbox.snapshot
    private var listener: ArselInboxListener?

    init() {
        listener = Arsel.inbox.addListener { [weak self] inbox in
            self?.inbox = inbox
            SdkEventLog.shared.log("inbox: \(inbox.cards.count) cards, \(inbox.unreadCount) unread")
        }
    }

    deinit {
        if let listener { Arsel.inbox.removeListener(listener) }
    }

    func refresh() {
        Task { @MainActor in
            let isCurrent = await Arsel.inbox.refresh()
            SdkEventLog.shared.log("inbox.refresh() -> \(isCurrent)")
        }
    }
}

private struct InboxCardView: View {
    let card: ArselInboxCard

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if !card.isRead { Circle().fill(Color.accentColor).frame(width: 8, height: 8) }
                Text(card.title).font(.subheadline.bold())
                Spacer()
                Button { Arsel.inbox.delete(card.id) } label: { Image(systemName: "trash") }
                    .accessibilityLabel("Delete")
            }
            if let url = card.imageUrl.flatMap(URL.init(string:)) {
                AsyncImage(url: url) { $0.resizable().scaledToFit() } placeholder: { Color.gray.opacity(0.2) }
                    .frame(maxHeight: 160)
            }
            Text(card.body).font(.footnote)
            ForEach(card.buttons) { button in
                Button(button.label) { tap(button) }.buttonStyle(.bordered)
            }
        }
        .padding(10)
        .background(Color.gray.opacity(0.12))
        .cornerRadius(8)
        .contentShape(Rectangle())
        .onTapGesture { Arsel.inbox.markRead(card.id) }
        .onAppear { Arsel.inbox.markViewed(card.id) }
    }

    private func tap(_ button: ArselInboxButton) {
        Arsel.inbox.markClicked(card.id, buttonId: button.id)
        let isLink = [ArselInboxButton.actionDeepLink, ArselInboxButton.actionUrl].contains(button.action)
        guard isLink, let url = button.value.flatMap(URL.init(string:)) else { return }
        UIApplication.shared.open(url)
    }
}
