import Foundation

/// Breaks the init-order cycle between the enqueue closure and `self`.
private final class DrainTrigger {
    var fire: (() -> Void)?
}

/// The engine behind the `Arsel` facade. All state mutation and all network
/// draining happen on one serial queue: drains are serialized by construction, and
/// there is exactly one writer for the state and queue files.
final class ArselCore {
    let config: ArselConfig
    private let serial = DispatchQueue(label: "sa.arsel.push.core", qos: .utility)
    private let log: ArselLog
    private let store: StateStore
    private let secrets: SecretStore
    private let requestQueue: RequestQueue
    private let drainer: Drainer
    let events: EventController
    let sessions: SessionTracker
    let installs: InstallTracker
    private let alreadyInstalled: Bool
    let push: PushController
    let inApp: InAppController
    private let inboxEngine: InboxEngine
    let inbox: ArselInbox
    private let onMain: (@escaping () -> Void) -> Void
    private let refreshLock = NSLock()
    private var refreshCalls: [String: [(Bool) -> Void]] = [:]

    /// Keeps logouts and logins in the same order on disk and on the serial queue.
    private let personLock = NSLock()
    private var drainScheduled = false
    private var consecutiveFailures = 0
    private var retryNotBeforeMs: Int64 = 0
    private let clock: () -> Int64
    private let wakeUp: (DispatchQueue, Int64, @escaping () -> Void) -> Void

    init(
        config: ArselConfig,
        directory: URL,
        inbox: ArselInbox = ArselInbox(),
        transport: Transport? = nil,
        secrets: SecretStore? = nil,
        clock: @escaping () -> Int64 = nowMillis,
        deviceSnapshot: @escaping () -> DeviceSnapshot = DeviceSnapshot.capture,
        wakeUp: @escaping (DispatchQueue, Int64, @escaping () -> Void) -> Void = { queue, waitMs, work in
            queue.asyncAfter(deadline: .now() + .milliseconds(Int(waitMs)), execute: work)
        },
        onMain: @escaping (@escaping () -> Void) -> Void = { work in DispatchQueue.main.async(execute: work) }
    ) {
        let log = ArselLog(level: config.logLevel)
        self.log = log
        self.clock = clock
        self.wakeUp = wakeUp
        self.onMain = onMain
        self.inbox = inbox
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.config = config
        self.store = StateStore(directory: directory, log: log)
        store.resumeChange()
        // Before anything can mint: `mirrorExtensionContext()` below creates the installation id
        // whenever an App Group is configured.
        self.alreadyInstalled =
            store.current.anonymousId != nil || store.current.installationId != nil
        #if canImport(Security)
        self.secrets = secrets ?? KeychainSecretStore(accessGroup: config.keychainAccessGroup)
        #else
        self.secrets = secrets ?? FileSecretStore(directory: directory)
        #endif
        if let version = store.loadedSchemaVersion, version < 3 {
            let hasSecret = self.secrets.read() != nil
            store.mutate { $0.upgrade(hasSecret: hasSecret) }
        }
        self.requestQueue = RequestQueue(directory: directory, log: log)
        // One instance, shared: a second URLSession would mean a second connection pool for the
        // same host, and the tests inject a single mock.
        let http = transport ?? URLSessionTransport(timeout: config.networkTimeout, log: log)
        self.drainer = Drainer(
            queue: requestQueue,
            store: store,
            secrets: self.secrets,
            transport: http,
            log: log,
            clock: clock)

        // Late-bound so the enqueue closure can be built before `self` is fully
        // initialized without capturing it.
        let trigger = DrainTrigger()
        let queueRef = requestQueue
        let enqueueRef: (QueuedRequest) -> Void = { request in
            queueRef.enqueue(request)
            trigger.fire?()
        }
        self.events = EventController(store: store, enqueue: enqueueRef, log: log, clock: clock)
        self.push = PushController(
            store: store, enqueue: enqueueRef, log: log, clock: clock, deviceSnapshot: deviceSnapshot,
            isQueued: { kind in queueRef.snapshot().contains { $0.kind == kind } })
        self.sessions = SessionTracker(store: store, events: events, clock: clock)
        self.installs = InstallTracker(store: store, events: events)

        let storeRef = store
        let drainerRef = drainer
        let clientKey = config.clientKey
        let baseUrl = config.baseUrl
        let inAppStore = InAppStore(directory: directory, log: log)
        // What is cached is from before the change of person or the update.
        let saved = store.current
        if saved.rebindPending, !saved.repairing || saved.identifyPending { inAppStore.mutate { $0.catalogueBody = nil } }
        self.inApp = InAppController(
            store: inAppStore,
            transport: http,
            secrets: self.secrets,
            enqueue: { request in
                // From a message that was still closing.
                if !storeRef.current.isBetweenPeople { enqueueRef(request) }
            },
            context: {
                let state = storeRef.current
                guard let installationId = state.installationId,
                      !state.rebindPending || state.repairing && drainerRef.isRegistrationRefused
                else { return nil }
                return (clientKey: clientKey, baseUrl: baseUrl, installationId: installationId)
            },
            log: log,
            clock: clock)
        let secretsRef = self.secrets
        let serialRef = serial
        self.inboxEngine = InboxEngine(
            directory: directory,
            owner: store.anonymousIdOrCreate(),
            transport: http,
            access: {
                let state = storeRef.current
                guard state.isRegisteredAsCurrentPerson, !state.secretRefused, let secret = secretsRef.read(),
                      let installationId = state.installationId, let anonymousId = state.anonymousId else { return nil }
                return InboxEngine.Access(
                    baseUrl: baseUrl, clientKey: clientKey, installationId: installationId, secret: secret,
                    anonymousId: anonymousId, externalId: state.externalId)
            },
            log: log,
            clock: clock,
            wakeUp: { waitMs, work in wakeUp(serialRef, waitMs, work) },
            onMain: onMain)
        inbox.start(engine: inboxEngine, refresh: { [weak self] done in
            guard let self else { return done(false) }
            self.refreshInbox(done)
        })
        inboxEngine.onDeviceNotFound = { [weak self] in self?.drainer.deviceRefused() }
        // Wired here rather than at a later call site: the cold-start session fires from
        // `Arsel.initialize` before any host code runs, so an observer attached afterwards would
        // miss the first `arsel.session_start` of every launch — which is the app-open trigger.
        self.events.onEvent = { [weak self] name, properties, timestampMs in
            self?.inApp.onEvent(name: name, properties: properties, timestampMs: timestampMs)
        }
        self.inApp.scheduleRefresh = { [weak self] in
            guard let self = self else { return }
            self.serial.async { self.inApp.refresh() }
        }

        trigger.fire = { [weak self] in self?.scheduleDrain() }
        drainer.onNeedsRegistration = { [weak self] in
            // Called from inside a drain, already on the serial queue.
            self?.push.registerIfNeeded(force: true, repairing: true)
        }
        drainer.onRebound = { [weak self] in
            self?.inApp.clearCatalogue()
            self?.inApp.scheduleRefresh?()
            self?.renewLeftOptOut()
        }
        drainer.onRegistered = { [weak self] in self?.registered(withNewSecret: $0) }
        drainer.onRegistrationRefused = { [weak self] in self?.inApp.scheduleRefresh?() }
        drainer.onIdentityAccepted = { [weak self] in self?.identityAccepted() }
        drainer.onReady = { [weak self] in self?.reloadInbox() }
        drainer.onNewInstallation = { [weak self] in self?.mirrorExtensionContext() }
        inApp.isChangingPerson = { storeRef.isChangingPerson }
        inApp.isRefetchDue = { storeRef.current.inAppRefetchAtMs > 0 && storeRef.current.inAppRefetchAtMs <= clock() }
        inApp.onAnswer = { [weak self] response in
            guard let self else { return }
            if response.result == .success, self.inApp.isRefetchDue() {
                self.store.mutate { $0.inAppRefetchAtMs = 0 }
            }
            self.drainer.deviceAnswered(response)
        }
        mirrorExtensionContext()
        let optOutsLeft = Set(store.current.optOutsBy), current = store.current.anonymousId
        let lastOptOut = optOutsLeft.first { $0 != current }
        // The logout or login was saved, and the registration for it not queued yet.
        let isNextPerson = store.current.isBetweenPeople && !requestQueue.snapshot().contains {
            $0.kind == .register && $0.body.contains(current ?? "")
        }
        if isNextPerson {
            serial.async {
                // The last person's, ahead of the next one's registration.
                if lastOptOut != nil { self.push.optOut() }
                self.requestQueue.dropRegistration()
                self.requestQueue.keepOptOut()
                self.store.mutate { $0.optOutsBy.removeAll { $0 != current } }
            }
        }
        if store.current.identifyPending {
            serial.async { self.sendStoredIdentity() }
        } else if isNextPerson {
            // Ahead of whatever the next person does.
            serial.async { self.push.registerIfNeeded() }
        }
        if let current, optOutsLeft.contains(current) { serial.async { self.finishOptOut(current) } }
        if store.current.optOutPending {
            serial.async {
                self.push.registerIfNeeded()
                self.push.optOut()
                self.store.mutate { $0.optOutPending = false }
            }
        }
        if store.current.inAppRefetchAtMs > 0 { serial.async { self.scheduleRefetch() } }
    }

    // MARK: Public-surface operations (each hops onto the serial queue)

    func track(_ name: String, properties: [String: Any] = [:]) {
        serial.async { self.events.track(name, properties: properties) }
    }

    /// For SDK-owned event names only. `track` refuses the `arsel.` prefix by design, and a screen
    /// view is one of ours: it carries trigger meaning the host cannot spell by convention.
    func trackReserved(_ name: String, properties: [String: Any] = [:]) {
        serial.async { self.events.trackReserved(name, properties: properties) }
    }

    func identify(externalId: String? = nil, email: String? = nil, phoneNumber: String? = nil) {
        let externalId = externalId?.nonBlank
        personLock.lock()
        defer { personLock.unlock() }
        // A different externalId is a different person: the same as a logout first.
        let newAnonymousId = externalId.flatMap { nameNextPerson($0) }
        serial.async {
            var email = email?.nonBlank
            var phone = phoneNumber?.nonBlank
            // Rejected here rather than stored: one malformed identifier would ride
            // every subsequent event, 400 each one, and silently drop them all.
            if let value = email, !Identifiers.isValidEmail(value) {
                self.log.e("identify(): '\(value)' is not a valid email address — ignored")
                email = nil
            }
            if let value = phone, !Identifiers.isValidPhone(value) {
                self.log.e("identify(): '\(value)' is not E.164 (e.g. +966501234567) — ignored")
                phone = nil
            }
            guard externalId != nil || email != nil || phone != nil else {
                self.log.w("identify() needs at least one of externalId, email or phoneNumber")
                return
            }
            let sendLeftBehind = newAnonymousId.map { _ in self.inboxEngine.leftBehindSender() }
            self.store.mutate { state in
                if let newAnonymousId { state.forgetPerson(newAnonymousId: newAnonymousId) }
                state.logIn(externalId)
                if let email { state.email = email }
                if let phone { state.phoneNumber = phone }
            }
            if newAnonymousId != nil { self.dropLastPerson() }
            sendLeftBehind?()
            self.push.registerIfNeeded()
            // Sent immediately rather than on the next track(): the merge is what
            // the caller asked for.
            self.events.trackReserved(EventBodies.identify)
        }
    }

    /// Logout. Rotates the anonymous identity so the next person on this device
    /// does not inherit the previous one's history, and forgets the identifiers.
    /// Deliberately does NOT touch the push opt-out — that is `optOut()`, and
    /// calling it here would permanently kill push on a shared device.
    func reset() {
        personLock.lock()
        defer { personLock.unlock() }
        guard let newAnonymousId = nameNextPerson(nil) else { return }
        serial.async {
            let sendLeftBehind = self.inboxEngine.leftBehindSender()
            self.store.mutate { $0.forgetPerson(newAnonymousId: newAnonymousId) }
            self.dropLastPerson()
            sendLeftBehind()
            self.push.registerIfNeeded()
            self.log.i("identity reset")
        }
    }

    /// On the caller's thread, holding `personLock`. Returns the new anonymous ID of another person.
    private func nameNextPerson(_ externalId: String?) -> String? {
        let newAnonymousId = store.name(externalId)
        if let newAnonymousId {
            inApp.closeShown?()
            inboxEngine.changeOwner(to: newAnonymousId)
        }
        return newAnonymousId
    }

    /// The new anonymous ID was confirmed before an opt-out could go. The device stays opted out.
    private func renewLeftOptOut() {
        let left = requestQueue.snapshot().filter { $0.kind == .unsubscribe }
        guard !left.isEmpty else { return }
        push.optOut()
        requestQueue.remove(ids: Set(left.map(\.id)))
    }

    private func dropLastPerson() {
        requestQueue.dropRegistration()
        requestQueue.keepOptOut()
        inApp.dropLastPerson()
    }

    /// Behind the registration, as in `identify()`.
    private func sendStoredIdentity() {
        requestQueue.dropRegistration()
        push.registerIfNeeded()
        events.trackReserved(EventBodies.identify)
        store.mutate { $0.identifyPending = false }
    }

    private func registered(withNewSecret: Bool) {
        if store.current.identifyPending {
            // An event that is still to be sent carries it too.
            if !drainer.isIdentityQueued { events.trackReserved(EventBodies.identify) }
            store.mutate { $0.identifyPending = false }
        }
        guard withNewSecret else { return }
        if store.current.optedOut { push.optOut() }
        inApp.scheduleRefresh?()
    }

    private func identityAccepted() {
        guard store.current.inAppRefetchAtMs == -1 else { return }
        store.mutate { $0.inAppRefetchAtMs = clock() + Self.refetchDelayMs }
        scheduleRefetch()
    }

    private func scheduleRefetch() {
        // Past the due time, as the two clocks can differ a little.
        let waitMs = max(0, store.current.inAppRefetchAtMs - clock()) + 500
        wakeUp(serial, min(waitMs, Self.refetchDelayMs + 500)) { [weak self] in
            self?.inApp.refresh()
            self?.reloadInbox()
        }
    }

    private static let refetchDelayMs: Int64 = 5_000

    /// On disk when it returns, with who made it.
    func optOut() {
        personLock.lock()
        defer { personLock.unlock() }
        let person = store.namedAnonymousId
        store.mutate { $0.optOutsBy.append(person) }
        serial.async { self.finishOptOut(person) }
    }

    private func finishOptOut(_ person: String) {
        push.optOut()
        store.mutate { $0.optOutsBy.removeAll { $0 == person } }
    }

    func setPushToken(_ token: String, vendor: ArselPushVendor) {
        serial.async {
            self.push.setToken(token, vendor: vendor)
            self.mirrorExtensionContext()
        }
    }

    func setEnablementStatus(_ status: ArselEnablementStatus) {
        serial.async { self.push.setEnablementStatus(status) }
    }

    func engagement(_ record: EngagementRecord) {
        serial.async { self.push.engagement(record) }
    }

    /// Ahead of the first session, so the install leads the timeline — guaranteed by FIFO on the
    /// serial queue, since no foreground notification can arrive before `Arsel.initialize` returns.
    func reportInstall() {
        serial.async { self.installs.reportIfNew(alreadyInstalled: self.alreadyInstalled) }
    }

    func onForeground() {
        serial.async {
            // Neither a pending registration nor a lost secret waits for the host to pass a token.
            // Ahead of the session event, which then carries the identity behind the registration.
            self.push.registerIfNeeded()
            self.drainer.recover()
            // Order matters: the session opens before the refresh, and its `arsel.session_start` is what drives
            // the in-app app-open trigger through the event observer. The refresh below only
            // covers a foreground that did NOT open a new session — inside the 30-minute gap the
            // catalogue can still have gone stale.
            self.sessions.onForeground()
            self.inApp.refresh()
            self.scheduleDrainLocked()
            // A card may have expired meanwhile.
            self.inboxEngine.announce()
            self.runInboxOnline()
        }
    }

    // MARK: Inbox

    /// The list may be another one now.
    private func reloadInbox() {
        inboxEngine.markStale()
        runInboxOnline()
    }

    /// A later turn of the serial queue, so an event that is waiting there goes first.
    private func runInboxOnline() {
        serial.async { self.inboxEngine.networkReturned() }
    }

    /// Calls of one person made while one is waiting share its answer.
    func refreshInbox(_ done: @escaping (Bool) -> Void) {
        let person = store.namedAnonymousId
        refreshLock.lock()
        refreshCalls[person, default: []].append(done)
        let isFirst = refreshCalls[person]?.count == 1
        refreshLock.unlock()
        guard isFirst else { return }
        // Somebody waits for this one, and so for what is queued before it.
        serial.async(qos: .userInitiated, flags: .enforceQoS) {
            self.refreshLock.lock()
            let calls = self.refreshCalls.removeValue(forKey: person) ?? []
            self.refreshLock.unlock()
            if !self.drainer.isReady {
                self.push.registerIfNeeded()
                self.drainer.recover()
                self.drainOnce(force: false)
            }
            let isCurrent = self.inboxEngine.run(isAsked: true)
            calls.forEach { $0(isCurrent) }
        }
    }

    func onNetworkReturned() {
        serial.async {
            self.scheduleDrainLocked()
            self.runInboxOnline()
        }
    }

    /// Main thread. The app goes to the background: gives what is unsent to the system.
    ///
    /// - Parameter begin: asks for time in the background. Takes what to do when that runs out, and returns
    ///   what gives it back. Each hand-over has its own, because the next can start before this one is done.
    func handOverInboxActions(
        begin: (_ onExpiry: @escaping () -> Void) -> () -> Void,
        upload: @escaping (_ requests: [InboxEngine.Request], _ done: @escaping () -> Void) -> Void
    ) {
        guard inboxEngine.hasUnsent else { return }
        let time = BackgroundTime()
        time.giveBack = begin { time.end() }
        // The queue may be busy with a request, and the app is suspended in a moment.
        serial.async {
            let requests = self.inboxEngine.unsentRequests()
            self.onMain {
                if requests.isEmpty { time.end() } else { upload(requests) { time.end() } }
            }
        }
    }

    /// Main thread only. Ends once, on whatever comes first: done or out of time.
    private final class BackgroundTime {
        var giveBack: (() -> Void)?

        func end() {
            giveBack?()
            giveBack = nil
        }
    }

    /// Attach the display surface.
    ///
    /// Set from `Arsel.initialize` under `#if canImport(UIKit)` rather than constructed here:
    /// `Core/` is Foundation-only by CI contract, so it cannot name a UIKit type. Until this is
    /// set, in-app resolves triggers and then releases the slot without drawing.
    func setInAppPresenter(_ present: @escaping (InAppMessage) -> Void) {
        serial.async { self.inApp.present = present }
    }

    /// Hold in-app messages back, or let them through again.
    func setInAppMessagingEnabled(_ enabled: Bool) {
        serial.async { self.inApp.setSuppressed(!enabled) }
    }

    /// A reserved sync push asked us to refetch. Never renders.
    func onInAppSyncRequested() {
        serial.async { self.inApp.onSyncRequested() }
    }

    /// Called by the presenter once a message closes, so the next trigger can be taken.
    func releaseInAppSlot() {
        serial.async { self.inApp.releaseActive() }
    }

    func recordInAppImpression(_ message: InAppMessage, triggerEventName: String?) {
        serial.async { self.inApp.recordImpression(message, triggerEventName: triggerEventName) }
    }

    func recordInAppClick(_ message: InAppMessage, buttonId: String) {
        serial.async { self.inApp.recordClick(message, buttonId: buttonId) }
    }

    func recordInAppSubmit(_ message: InAppMessage, submission: [String: String]) {
        serial.async { self.inApp.recordSubmit(message, submission: submission) }
    }

    func recordInAppDismiss(_ message: InAppMessage, visibleSeconds: Int64) {
        serial.async { self.inApp.recordDismiss(message, visibleSeconds: visibleSeconds) }
    }

    func onBackground() {
        serial.async { self.sessions.onBackground() }
    }

    var anonymousId: String {
        store.namedAnonymousId
    }

    func diagnostics() -> ArselDiagnostics {
        serial.sync {
            let state = store.current
            return ArselDiagnostics(
                sdkVersion: Wire.sdkVersion,
                configError: nil,
                anonymousId: state.anonymousId,
                hasAssertedIdentity: state.externalId != nil || state.email != nil || state.phoneNumber != nil,
                installationId: state.installationId,
                hasPushToken: state.pushToken != nil,
                pushVendor: state.pushVendor,
                hasDeviceSecret: secrets.read() != nil && !state.secretRefused,
                optedOut: state.optedOut,
                enablementStatus: state.enablementStatus,
                pendingRequests: requestQueue.count,
                lastResponseCode: state.lastResponseCode,
                lastResponsePath: state.lastResponsePath,
                lastResponseAtMs: state.lastResponseAtMs)
        }
    }

    func flushNow() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            serial.async {
                self.drainOnce(force: true)
                self.inboxEngine.flush()
                continuation.resume()
            }
        }
    }

    // MARK: Drain scheduling

    /// Callable from any thread; coalesces to one queued drain.
    func scheduleDrain() {
        serial.async { self.scheduleDrainLocked() }
    }

    private func scheduleDrainLocked() {
        guard !drainScheduled else { return }
        drainScheduled = true
        serial.async {
            self.drainScheduled = false
            self.drainOnce(force: false)
        }
    }

    private func drainOnce(force: Bool) {
        // Honor Retry-After / backoff, except for an explicit flushNow().
        if !force && clock() < retryNotBeforeMs { return }
        guard let baseUrl = URL(string: config.baseUrl) else { return }
        let context = Drainer.Context(
            clientKey: config.clientKey,
            baseUrl: baseUrl,
            installationId: store.installationIdOrCreate())
        switch drainer.drain(context: context, force: force) {
        case .drained:
            consecutiveFailures = 0
            retryNotBeforeMs = 0
        case .retryLater(let retryAfterMs):
            consecutiveFailures += 1
            let waitMs = RetryPolicy.backoffMs(
                attempt: consecutiveFailures,
                retryAfterMs: retryAfterMs)
            retryNotBeforeMs = clock() + waitMs
            wakeUp(serial, waitMs) { [weak self] in self?.drainOnce(force: false) }
        }
    }

    // MARK: Extension context

    /// Mirror the non-secret facts a Notification Service Extension needs for
    /// `delivered` engagements into the App Group container. The device secret is NOT
    /// here — it stays in the Keychain, shared via `keychainAccessGroup`.
    private func mirrorExtensionContext() {
        #if canImport(Darwin)
        guard let groupId = config.appGroupId,
              let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: groupId) else { return }
        let url = container.appendingPathComponent("arsel-extension-context.json")
        try? extensionContext()?.write(to: url, options: .atomic)
        #endif
    }

    /// What `ExtensionContext.decode` reads.
    func extensionContext() -> Data? {
        var context: [String: Any] = [
            "clientKey": config.clientKey,
            "baseUrl": config.baseUrl,
            "installationId": store.installationIdOrCreate(),
        ]
        if let accessGroup = config.keychainAccessGroup {
            context["keychainAccessGroup"] = accessGroup
        }
        return try? JSONSerialization.data(withJSONObject: context)
    }

    // MARK: Default storage location

    static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("sa.arsel.push", isDirectory: true)
    }
}
