# Inbox

Message cards that stay in your app until the user deletes them or they expire. The SDK keeps the list and
tells the server what the user did. Your app draws the screen.

The inbox needs no push, no notification permission and no login.

## Show the list

```swift
let snapshot = Arsel.inbox.snapshot      // from the phone, never waits for the network
snapshot.cards                           // in the server's order: draw them as they come
snapshot.unreadCount                     // for a badge
snapshot.lastUpdatedAt                   // nil until the first list arrives
```

Keep the screen in step with a listener. It runs on the main thread, once when you add it and then on every
change of a card. A refresh that brings nothing new does not call it, so it is safe to refresh from one:

```swift
final class InboxModel: ObservableObject {
    @Published private(set) var inbox = Arsel.inbox.snapshot
    private var listener: ArselInboxListener?

    init() {
        listener = Arsel.inbox.addListener { [weak self] in self?.inbox = $0 }
    }

    deinit {
        if let listener { Arsel.inbox.removeListener(listener) }
    }
}
```

`Arsel.inbox` is always the same object, so you can keep it and add listeners before `Arsel.initialize()`.
Until then the list is empty and the other calls do nothing; a listener is first called after it. The SDK
holds a listener until you remove it.

## Say what the user did

```swift
Arsel.inbox.markViewed(card.id)                          // the card is on the screen
Arsel.inbox.markRead(card.id)                            // the user opened it
Arsel.inbox.markClicked(card.id, buttonId: button.id)    // also marks it read
Arsel.inbox.delete(card.id)
```

Call `markViewed` when the user can see the card. In SwiftUI, `onAppear` is not enough: a plain `VStack` in a
`ScrollView` calls it for every card at once, also for those below the screen, and they would all count as
viewed. The sample app (`InboxSection.swift`) checks that the middle of the card is on the screen.

Each shows in the snapshot at once and is sent in the background, together with those of the next two seconds.
A repeat does nothing.

The SDK opens no links. For a tapped button, look at `button.action`:

| `action` | Do |
| --- | --- |
| `ArselInboxButton.actionDeepLink` | route `button.value` inside your app |
| `ArselInboxButton.actionUrl` | open `button.value` in a browser |
| `ArselInboxButton.actionNone` | nothing. An action a later server adds also arrives as this |

## When the list is refreshed

The SDK asks the server when the app comes to the foreground, at most as often as the server allows, which is
normally every five minutes, and a few seconds after a login. Call `refresh()` for pull to refresh and when your inbox
screen opens:

```swift
let isCurrent = await Arsel.inbox.refresh()    // false: no answer, the list on the phone stays
```

A card taken back in the dashboard leaves the phone at the next refresh.

When the server is busy it tells the phone how long to wait. Only `refresh()` may ask once before that.

## Offline

The last list stays on the phone. Views, reads, clicks and deletes are saved and go out when there is a
connection again: at once while the app is open. When the app goes to the background, what is unsent is
handed to iOS, which sends it later, also after it has ended the app. If the user swipes the app away, it
goes out at the next start.

While a busy server (HTTP 429) has asked the phone to wait, nothing is handed to iOS. It stays saved, and the
SDK sends it once the wait is over and the app is open.

## Whose list it is

The list belongs to this phone and its [anonymous ID](identity.md).

- The first `identify()` keeps it.
- `reset()`, or `identify()` with another `externalId`, removes it from memory and disk at once. The next
  person starts with their own list once the server has confirmed the change.
- Somebody who logs out and in again starts over: cards are unread again, and deleted ones are back.
- What the user did right before a logout is tried once. It is lost when the phone is offline or the app is
  closed before it has gone out. While the phone waits after an error from the server, it is not tried and is
  lost too.
