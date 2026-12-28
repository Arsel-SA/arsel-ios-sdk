# Changelog

All notable changes to the Arsel iOS SDK.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[SemVer](https://semver.org/): breaking changes to the public API wait for a major release.

## [Unreleased]

### Breaking changes

No public function changed, so existing code builds as it is. These change what a call does. The backend
stays compatible with every released SDK version, so nobody has to update.

- **`identify()` with a different `externalId` now does a `reset()` first,** which gives a new anonymous ID
  and drops the stored email and phone number.
  It also ends the open session, so the next return to the app starts a new one and can trigger "app
  open" messages.
  *What to do:* pass the email and phone number again if they still apply, and do not keep the anonymous
  ID across logins.
- **An in-app message on screen closes when the person changes.** No dismissal is reported for it.
  *What to do:* nothing, unless you call `reset()` or `identify()` while a message you need is open.
- **After a logout, in-app messages wait until the server confirms it.** Without a connection none show.
  *What to do:* nothing, unless your app expects a message right after `reset()`. Do not rely on that.
- **The installation ID can change,** when the device lost its device secret and registers again.
  *What to do:* read it from the SDK when you need it instead of storing it for good.
- **A blank identifier counts as not given.** A blank `externalId` used to be stored.
  *What to do:* call `reset()` to log somebody out, not `identify()` with an empty ID.

- **A device without a push token now registers,** and so does one whose user opted out before the first
  registration. It gets the inbox and in-app messages, which need no push. Whoever opted out
  before the first registration is registered without the push token. A device with a token registers once
  more after the update.
  *What to do:* nothing, unless in-app messages should not reach people without push.
- **That registration can undo a link your server made.** It sends the anonymous ID. A device your server
  linked to a contact with `POST /v1/push/devices` moves to the anonymous contact if the app never calls
  `identify()`. A new push token or a new version of your app already did this before.
  *What to do:* call `identify()` in the app, which lasts, or link the device again after its first start
  with the update.

### Added

- **Inbox:** saved message cards for a screen your app draws. `Arsel.inbox` has the list and the unread
  count, `refresh()`, `markViewed`, `markRead`, `markClicked`, `delete` and a listener. It works offline and
  without push, permission or login, and `reset()` empties it. See [docs/inbox.md](docs/inbox.md).
- **Registration without a push token.** While the organization has push switched off, the device registers
  without its token, and with it once push is on.

### Fixed

- **One unreadable entry lost the whole list.** A queued request left by a newer SDK version emptied
  the queue, and one malformed element in the in-app answer hid every message. Each now costs only
  itself.
- **After a logout, the last person's in-app messages could still appear.** `reset()` now removes
  them from the device. Events tracked until the server confirms are kept and sent as usual.
- **`identify()` with another `externalId` left the device on the previous person's contact.** The
  first login of an anonymous user still keeps the anonymous ID, so their history merges as before.
- **A logout after `optOut()` did not move the device to the new anonymous contact.** It does now,
  and the opt-out stays in force. A device that 1.4.1 left with the last person this way moves on the
  first start after the update.
- **A logout or login was lost when the app ended while a slow request was running.** The next start still
  had the last person signed in, or nobody. `reset()` and the `externalId` given to `identify()` are now on
  disk when the call returns.
- **Reading `Arsel.anonymousId` could block the caller for as long as a request took.** It now
  answers at once, and still returns the new ID right after `reset()`.
- **A device that lost its device secret could never report again until a reinstall.** It now comes
  back with its push token, and an opt-out made meanwhile reaches the
  server. A route the server does not have no longer costs the device its secret either. If the Keychain cannot
  store a secret, for example because of a wrong `keychainAccessGroup`, the device keeps its
  installation ID and the SDK logs an error.
- **An opt-out made offline was lost when the next person opted out too.** The second one replaced it. Both
  now go out, each for the person who made it.
- **Events waited while the organization had push switched off.** The server then refuses the device's
  registration, and everything behind it in the queue stayed there until it was dropped after seven
  days. Events and an opt-out now go out regardless, at their usual pace. Only an opt-out made after a
  logout waits until the server has taken the logout, or it would unsubscribe the person who left. The
  registration is tried again when the app is used, after a wait of its own of up to 7.5 minutes.
- **An opt-out could be lost.** Made before the first registration had gone through, it was never sent
  and the device was registered anyway; made offline, it was dropped after seven days. It is now sent
  after the registration and stays queued until it is delivered. While it cannot be sent it delays
  nothing else and does not wake the app. An opt-out that 1.4.1 or earlier had refused goes out too.

## [1.4.1] — 2026-12-13

### Fixed

- **Upgrading from 1.0.0 or 1.1.0 no longer resets the device.** 1.2.0 through 1.4.0 could not read
  the state file those versions wrote, so the first launch after the upgrade started from empty
  state: a new installation and anonymous ID, the stored identity and in-app push opt-out forgotten,
  and `arsel.app_installed` sent again. The SDK now reads every earlier release's file, and a field
  it cannot read costs only that field. Devices that already upgraded to 1.2.0–1.4.0 keep the
  identity they have now; theirs was replaced on that upgrade.

## [1.4.0] — 2026-09-15

### Added

- **Automatic push tracking, on by default.** Taps (`opened`, `clicked`, `dismissed`) and foreground
  pushes (`displayed`) are reported with no delegate code, as Android and web already do. The SDK
  patches whichever object becomes the `UNUserNotificationCenter` delegate, before or after
  `initialize`, and still runs that object's own methods; with no delegate at all it installs one
  that handles taps. Apps that never called the handlers reported no opens or clicks before this.
  Apps that already call `handleNotificationResponse` / `handleForegroundNotification` need no change
  and still count each engagement once. `ArselConfig(automaticPushTracking: false)` turns it off.

### Changed

- **A repeated engagement is dropped on the device.** The API already kept one per message and type;
  the SDK now skips the request too. Push wrappers such as React Native Firebase, FlutterFire and
  Expo forward each tap to the delegate they replaced, so with automatic tracking a tap would
  otherwise be sent twice.

## [1.3.0] — 2026-09-08

### Added

- **Images in in-app messages.** The presenter loads a message's image off the main queue and draws
  it above the headline, which is what `IMAGE_ONLY` had always needed and never had. The URL must
  be `https`. The view stays hidden until it has something to draw, so a slow network never leaves
  a gap the text then jumps past, and a failed load removes the view and keeps the message — a
  blank rectangle reads as a product bug in a way that "no image" does not.

- **Four in-app layouts: `HALF_INTERSTITIAL`, `ALERT`, `FORM` and `RATING`.** The first anchors the
  panel to the lower half so the app stays partly visible; the second is the compact, centred,
  text-only alert shape, and never draws an image even when the campaign carries one.

  `FORM` and `RATING` draw inputs — text, email, tel, dropdown, radio, checkbox and a star/NPS
  rating — and report the answers on a new `submitted` beacon. A required field left empty blocks
  submission and focuses itself rather than sending a partial answer. Answers are keyed by
  `fieldId`. The bundle deliberately does not carry the destination property, so the SDK cannot
  name where an answer lands; the API resolves each id against the campaign it stored.

- **Custom HTML messages.** The `CUSTOM_HTML` layout renders markup written in the Arsel dashboard
  instead of a headline, body and buttons. It draws into a `WKWebView` loaded with a **nil base URL**, which gives the page a unique origin with no
  same-origin access to the app's resources. State is non-persistent, so a creative leaves no
  cookies or local storage behind, and inline media playback needs a user gesture.

  JavaScript is off unless the campaign's author explicitly enabled it.

  With script on, the creative talks to the SDK over a `WKScriptMessageHandler`, which carries only property-list values — the page can describe
  an intent but can never name a Swift method, selector or object. It posts
  `arsel:dismiss`, `arsel:track`, `arsel:button`, `arsel:submit` and `arsel:resize` — and it posts
  them with `parent.postMessage`, exactly as it would on the web, because the SDK injects a shim
  that forwards those posts. **One snippet works unchanged on web, iOS and Android.**

  A button is named by id and resolved against the campaign's own buttons, so markup can ask for an
  action the author defined but can never invent a destination. Submissions are bounded, heights are
  clamped to 90% of the screen, and a tap that would navigate the sandbox opens in the system
  browser instead. See the web SDK's `docs/custom-html-messages.md` for the authoring contract.

- **`arsel:track` from a custom-HTML creative carries properties.** They ride the same `track()`
  the host app uses. Keys and values are bounded, and a value that is not a string, finite number
  or boolean is dropped rather than serialised — the API types properties as primitives. A
  malformed property never costs you the event.

  Every layout above is withheld by the API from any build below 1.3.0, so an older SDK is never
  offered a layout it cannot draw and nothing has to be released in lockstep.

### Fixed

- **Jittered retry backoff.** The curve (5s, doubling, capped at 5 minutes) and `Retry-After` were
  already honoured, but both were exact — so every device that regained connectivity or foregrounded
  at the same moment retried on the same schedule, and a fleet rate-limited inside one window
  received an identical `Retry-After` and returned in lockstep. Waits now carry up to 50% jitter,
  never below the server's stated floor. Extracted as `RetryPolicy`, mirroring the web and Android
  SDKs.

## [1.2.0] — 2026-09-02

### Added

- **`arsel.app_installed`.** Emitted once, on the first launch after the app is installed, ahead of
  that launch's `arsel.session_start`. Carries `app_version`, `sdk_version` and `platform`. Its flag
  lives beside the rest of the SDK's state, which the OS deletes with the app, so a reinstall counts
  again while `reset()` and `optOut()` do not.

  **Devices that already have your app get no install event when they update to this version.** They
  are seeded silently on their first launch: emitting would have reported the entire installed base
  as installs on the day you shipped. Install-based segments start empty and fill forward.

## [1.1.0] — 2026-08-23

### Added

- **`diagnostics()` answers before initialization.** It previously returned `nil` when nothing had
  started — exactly the state an integrator reaches for it in — so a refused start looked identical
  to never having called `initialize()`. It now reports the refusal reason in `configError`,
  matching the field the web and Android SDKs gained in the same release.

### Fixed

- **The loopback exemption was a prefix match.** `http://localhost.evil.com` satisfied
  `hasPrefix("http://localhost")` and was exempted from the HTTPS requirement despite being an
  attacker-controlled host that is not loopback at all. The match is anchored now.

### Internal

- The `UserNotifications` surface is now covered by tests, and a `push-smoke` target drives a real
  notification through `xcrun simctl push` on a simulator and asserts the SDK reported it. Three
  tests that need an app host are deliberately absent: `UNUserNotificationCenter.current()` traps
  with `bundleProxyForCurrentProcess is nil` in a SwiftPM test bundle, before any guard can run.
  A simulator CI cannot be granted notification authorisation, so the smoke job reports that path
  as explicitly skipped rather than passing it by omission.


## [1.0.0] — 2026-08-17

Initial release: the iOS implementation of the Arsel wire contract, at parity with the Android and
web SDKs.

### Added

- **Events API** — `track()`, `identify()`, `reset()`, `flushNow()`, `anonymousId`,
  `diagnostics()`. Durable file-backed queue (persist before send, oldest-first, stop at first
  retryable failure, 7-day age cap), per-event persisted `Idempotency-Key` UUIDs with deterministic
  batch keys, `{events: [...]}` batching up to 50, snake_case `IngestEventDto` bodies, client-side
  E.164/email validation, `arsel.` reserved-prefix rejection.
- **Sessions** — `arsel.session_start` / `arsel.session_end` from UIApplication lifecycle
  notifications; 30-minute gap; end events backdated to the real background moment; process-death
  clamp so a dead foregrounded session is dropped unclosed rather than closed days long.
- **Push API** — `setPushToken(apns:)`, registration carrying the `anonymousId` so a subscription
  lands on the same contact the events built, device secret in the Keychain
  (`AfterFirstUnlockThisDeviceOnly`), durable `optOut()`, five-state enablement reporting,
  `requestNotificationPermission()` (never called by `initialize`).
- **Direct APNs.** Arsel signs with your own `.p8` auth key and talks to Apple itself, so no
  Firebase project sits in the iOS path. Registration reports `apnsEnvironment`, read from the
  embedded provisioning profile's `aps-environment` entitlement rather than `#if DEBUG` — a compile
  flag describes how the code was built, not how it was signed, and would mislabel a TestFlight
  build compiled with debug symbols. One uploaded key therefore serves debug, TestFlight and App
  Store builds.
- **Engagements** — delegate helpers for `opened` / `clicked` / `dismissed` / `displayed`
  (one engagement per tap), signature echo (`arsel_sig` / `arsel_kid`), batch envelope up to 50.
- **`ArselNotificationExtension`** — standalone Notification Service Extension helper: `delivered` engagements
  (best-effort, App Group + shared Keychain access group) and rich media attachment.
- **CI** — Linux `swift test` (the Foundation-only core) plus macOS `xcodebuild`/`swift test` for
  the iOS surface.

### Known limitations

- `delivered` engagements depend on Notification Service Extension execution, which iOS does not
  guarantee.
- An FCM registration token minted on iOS is not addressable by Arsel and is not accepted; pass the
  APNs token from `didRegisterForRemoteNotificationsWithDeviceToken`. An app that runs Firebase
  Messaging for its own reasons is unaffected.
