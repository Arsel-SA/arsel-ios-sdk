import XCTest
@testable import Arsel

/// The inbox end to end through `ArselCore`, against a backend that answers as the real one does.
final class InboxTests: XCTestCase {
    private var directory = tempDirectory()
    private let backend = FakeBackend()
    private let secrets = InMemorySecretStore()
    private var nowMs: Int64 = 1_796_000_000_000
    private var timers: [(dueMs: Int64, work: () -> Void)] = []
    private var onMain: [() -> Void] = []
    private let lock = NSLock()

    private var inbox: FakeInbox { backend.inbox }

    private func makeCore() -> ArselCore {
        ArselCore(
            config: ArselConfig(clientKey: "pub_test", baseUrl: "https://api.example.test", logLevel: .none),
            directory: directory, transport: backend, secrets: secrets,
            clock: { self.nowMs }, deviceSnapshot: { DeviceSnapshot() },
            wakeUp: { queue, waitMs, work in
                self.lock.lock()
                self.timers.append((self.nowMs + waitMs, { queue.async(execute: work) }))
                self.lock.unlock()
            },
            onMain: { work in
                self.lock.lock()
                self.onMain.append(work)
                self.lock.unlock()
            })
    }

    /// What the list is when the app starts again now. On its own files and offline, so that this start
    /// changes nothing for the rest of the test.
    private func listAfterARestart() throws -> ArselInboxSnapshot {
        let copy = tempDirectory().appendingPathComponent("copy"), offline = FakeBackend()
        try FileManager.default.copyItem(at: directory, to: copy)
        offline.isDown = true
        let core = ArselCore(
            config: ArselConfig(clientKey: "pub_test", baseUrl: "https://api.example.test", logLevel: .none),
            directory: copy, transport: offline, secrets: InMemorySecretStore(),
            clock: { [nowMs] in nowMs }, deviceSnapshot: { DeviceSnapshot() }, wakeUp: { _, _, _ in }, onMain: { _ in })
        return core.inbox.snapshot
    }

    /// Lets everything the calls before it caused run.
    private func run(_ core: ArselCore) {
        for _ in 0..<8 { _ = core.diagnostics() }
    }

    /// Time passes, and what was planned for it happens.
    private func pass(_ ms: Int64, _ core: ArselCore) {
        fire(after: ms)
        run(core)
    }

    private func fire(after ms: Int64) {
        nowMs += ms
        lock.lock()
        let due = timers.filter { $0.dueMs <= nowMs }
        timers.removeAll { $0.dueMs <= nowMs }
        lock.unlock()
        due.forEach { $0.work() }
    }

    private func runMain() {
        lock.lock()
        let work = onMain
        onMain = []
        lock.unlock()
        work.forEach { $0() }
    }

    @discardableResult
    private func refresh(_ core: ArselCore) -> Bool {
        final class Answer: @unchecked Sendable { var isCurrent = false }
        let done = expectation(description: "refresh"), answer = Answer(), inbox = core.inbox
        Task {
            answer.isCurrent = await inbox.refresh()
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
        run(core)
        return answer.isCurrent
    }

    /// What the system gets when the app goes to the background now.
    private func handOver(_ core: ArselCore) -> [InboxEngine.Request] {
        var handedOver: [InboxEngine.Request] = []
        core.handOverInboxActions(begin: { _ in {} }, upload: { requests, done in
            handedOver = requests
            done()
        })
        run(core)
        runMain()
        return handedOver
    }

    private func openedCore() -> ArselCore {
        let core = makeCore()
        core.onForeground()
        run(core)
        return core
    }

    private func campaigns(_ core: ArselCore) -> [String] {
        core.inbox.snapshot.cards.map { String($0.id.prefix { $0 != "-" }) }
    }

    private func id(_ campaign: String, _ core: ArselCore) -> String {
        core.inbox.snapshot.cards.first { $0.id.hasPrefix("\(campaign)-") }?.id ?? "none"
    }

    private var savedFile: String {
        (try? String(contentsOf: directory.appendingPathComponent("inbox.json"), encoding: .utf8)) ?? ""
    }

    private func types(_ batch: [String: Any]) -> [String] {
        (batch["actions"] as! [[String: Any]]).map { $0["type"] as! String }
    }

    // MARK: The list

    func testAPhoneWithoutPushLoginOrPermissionGetsTheListInTheServersOrder() {
        inbox.campaigns = ["c2", "c9", "c1"]
        let core = makeCore()
        XCTAssertNil(core.inbox.snapshot.lastUpdatedAt, "not loaded is not the same as empty")
        core.onForeground()
        run(core)

        XCTAssertEqual(campaigns(core), ["c2", "c9", "c1"])
        XCTAssertEqual(core.inbox.snapshot.unreadCount, 3, "from the list held, not from the server's number")
        XCTAssertEqual(core.inbox.snapshot.lastUpdatedAt, Date(timeIntervalSince1970: Double(nowMs) / 1000))
        XCTAssertEqual(inbox.lists.count, 1)
        XCTAssertEqual(inbox.lists[0].query, "installationId=\(core.diagnostics().installationId!)&types=basic")
        XCTAssertEqual(inbox.lists[0].headers["X-Arsel-Device-Auth"], secrets.secret)
        XCTAssertEqual(inbox.lists[0].headers["X-Arsel-Anonymous-ID"], core.anonymousId)
    }

    func testEveryFieldOfACard() throws {
        inbox.campaigns = ["c1"]
        inbox.extra["c1"] = [
            "campaignId": "camp", "category": "news", "pinned": true, "data": ["a": "b", "n": 1],
            "expiresAt": "2027-01-27T09:00:00.000Z", "addedLater": ["x": 1],
            "content": [
                "title": "خصم الشتاء", "body": "B", "image": "https://cdn.example.test/ا.png",
                "buttons": [
                    ["id": "b1", "label": "Go", "action": "deep_link", "value": "shop://sale"],
                    ["id": "b2", "label": "Later", "action": "add_to_calendar", "value": "x"], ["id": "b3"], 7,
                ] as [Any],
            ] as [String: Any],
        ]
        let card = try XCTUnwrap(openedCore().inbox.snapshot.cards.first)
        XCTAssertEqual(card.campaignId, "camp")
        XCTAssertEqual(card.title, "خصم الشتاء")
        XCTAssertEqual(card.imageUrl, "https://cdn.example.test/ا.png")
        XCTAssertEqual(card.buttons.map(\.action), ["deep_link", "none"], "an unknown action does nothing")
        XCTAssertEqual(card.buttons.first?.value, "shop://sale")
        XCTAssertEqual(card.data, ["a": "b"])
        XCTAssertEqual(card.category, "news")
        XCTAssertTrue(card.isPinned)
        XCTAssertEqual(card.deliveredAt, Date(timeIntervalSince1970: 1_798_448_400))
        XCTAssertNotNil(card.expiresAt)
    }

    func testACardThatCannotBeReadCostsOnlyItself() {
        inbox.raw = [
            NSNull(), 7, "x", [String: Any](), ["id": "h", "type": "hologram", "content": ["title": "t"]],
            ["id": "n", "type": "basic", "content": "text", "deliveredAt": "2026-12-28T09:00:00.000Z"],
        ]
        XCTAssertEqual(campaigns(openedCore()), ["c1", "c2"])
    }

    func testAnExpiredCardGoesByTheServersClock() {
        inbox.campaigns = ["c1"]
        // This phone is three days ahead of the server.
        inbox.serverTimeMs = nowMs - 3 * 86_400_000
        inbox.extra["c1"] = ["expiresAt": InAppParser.isoTimestamp(nowMs - 3 * 86_400_000 + 60_000)]
        let core = openedCore()
        XCTAssertEqual(core.inbox.snapshot.unreadCount, 1)
        nowMs += 61_000
        XCTAssertEqual(core.inbox.snapshot.cards, [])
        XCTAssertEqual(core.inbox.snapshot.unreadCount, 0)
    }

    func testAPhoneWhoseClockWasPutRightShowsItsCardsAgain() {
        inbox.campaigns = ["c1"]
        let serverMs = nowMs
        inbox.serverTimeMs = serverMs
        inbox.extra["c1"] = ["expiresAt": InAppParser.isoTimestamp(serverMs + 86_400_000)]
        nowMs = serverMs - 3 * 86_400_000
        let core = openedCore()
        XCTAssertEqual(campaigns(core), ["c1"])

        nowMs = serverMs + 300_000
        inbox.serverTimeMs = nowMs
        XCTAssertEqual(campaigns(core), [], "three days late by the old difference")
        core.onForeground()
        run(core)
        XCTAssertEqual(campaigns(core), ["c1"])
        refresh(core)
        XCTAssertNotNil(inbox.lists.last?.headers["If-None-Match"])
    }

    // MARK: Actions

    func testActionsShowAtOnceAndReachTheServerTogether() {
        inbox.campaigns = ["c1", "c2", "c3"]
        let core = openedCore()
        let (c1, c2, c3) = (id("c1", core), id("c2", core), id("c3", core))
        core.inbox.markViewed(c1)
        core.inbox.markRead(c1)
        core.inbox.markClicked(c2, buttonId: "b1")
        core.inbox.delete(c3)
        // Nothing new in any of these.
        core.inbox.markViewed(c1)
        core.inbox.markRead(c2)
        core.inbox.markClicked(c2)
        core.inbox.markRead(c3)
        core.inbox.markRead("unknown")

        XCTAssertEqual(core.inbox.snapshot.cards.map(\.id), [c1, c2])
        XCTAssertEqual(core.inbox.snapshot.unreadCount, 0)
        XCTAssertEqual(core.inbox.snapshot.cards.map(\.isClicked), [false, true])
        XCTAssertEqual(inbox.batches.count, 0)

        let happenedAt = nowMs
        pass(2_000, core)
        XCTAssertEqual(inbox.batches.count, 1)
        let batch = inbox.batches[0]
        XCTAssertEqual(types(batch), ["viewed", "read", "clicked", "deleted"])
        XCTAssertEqual(batch["installationId"] as? String, core.diagnostics().installationId)
        XCTAssertEqual(batch["types"] as? [String], ["basic"])
        XCTAssertEqual(batch["sentAt"] as? String, InAppParser.isoTimestamp(nowMs), "this phone's clock as it is")
        let click = (batch["actions"] as! [[String: Any]])[2]
        XCTAssertEqual(click["messageId"] as? String, c2)
        XCTAssertEqual(click["buttonId"] as? String, "b1")
        XCTAssertEqual(click["occurredAt"] as? String, InAppParser.isoTimestamp(happenedAt))
        XCTAssertEqual(inbox.actionHeaders[0]["X-Arsel-Anonymous-ID"], core.anonymousId)

        XCTAssertTrue(refresh(core))
        XCTAssertEqual(core.inbox.snapshot.cards.map(\.id), [c1, c2])
        XCTAssertEqual(core.inbox.snapshot.unreadCount, 0)
        XCTAssertEqual(inbox.batches.count, 1)
    }

    func testMoreThanFiftyActionsGoInSeveralCalls() {
        inbox.campaigns = (0..<60).map { "c\($0)" }
        let core = openedCore()
        core.inbox.snapshot.cards.forEach { core.inbox.markViewed($0.id) }
        pass(2_000, core)
        XCTAssertEqual(inbox.batches.map { types($0).count }, [50, 10])
    }

    func testOneActionTheServerRefusesDoesNotCostTheOthers() {
        inbox.campaigns = ["c1", "c2", "c3"]
        inbox.refusedType = "clicked"
        let core = openedCore()
        core.inbox.markRead(id("c1", core))
        core.inbox.markClicked(id("c2", core))
        core.inbox.delete(id("c3", core))
        pass(2_000, core)
        XCTAssertEqual(Set(inbox.counted), ["c1 read", "c3 deleted"])
        let calls = inbox.batches.count
        refresh(core)
        XCTAssertEqual(inbox.batches.count, calls, "it is not tried for ever")
    }

    func testAnActionMadeWhileOthersAreBeingSentIsKeptForTheNextCall() {
        let core = openedCore()
        let second = id("c2", core)
        core.inbox.markRead(id("c1", core))
        backend.onRequest = { path in
            if path.hasSuffix("/actions") { core.inbox.markRead(second) }
        }
        XCTAssertTrue(refresh(core))
        backend.onRequest = nil
        XCTAssertEqual(core.inbox.snapshot.unreadCount, 0)
        pass(2_000, core)
        XCTAssertEqual(inbox.counted, ["c1 read", "c2 read"])
    }

    func testAnAnswerFromBeforeAnActionDoesNotUndoIt() {
        let core = openedCore()
        let card = id("c1", core)
        backend.onRequest = { path in
            if path.hasSuffix("/messages") { core.inbox.markRead(card) }
        }
        refresh(core)
        backend.onRequest = nil
        XCTAssertEqual(core.inbox.snapshot.unreadCount, 1)
        pass(2_000, core)
        refresh(core)
        XCTAssertEqual(core.inbox.snapshot.unreadCount, 1)
        XCTAssertEqual(inbox.counted, ["c1 read"])
    }

    // MARK: Offline

    func testOfflineTheListAndTheActionsOutliveARestart() {
        var core = openedCore()
        backend.isDown = true
        core.inbox.markRead(id("c1", core))
        core.inbox.delete(id("c2", core))
        core = makeCore()
        XCTAssertEqual(campaigns(core), ["c1"])
        XCTAssertEqual(core.inbox.snapshot.unreadCount, 0)
        XCTAssertFalse(refresh(core))
        XCTAssertEqual(campaigns(core), ["c1"])

        backend.isDown = false
        nowMs += 3_600_000
        core.onForeground()
        run(core)
        XCTAssertEqual(inbox.counted, ["c1 read", "c2 deleted"])
        XCTAssertEqual(campaigns(core), ["c1"])
    }

    func testAnEventWithoutAnAnswerIsSentAgainByItself() {
        let core = openedCore()
        backend.isDown = true
        core.track("later")
        run(core)
        backend.isDown = false
        pass(600_000, core)
        XCTAssertEqual(backend.events.filter { $0["event"] as? String == "later" }.count, 1)
    }

    func testActionsGoOutAsSoonAsTheNetworkIsBack() {
        let core = openedCore()
        backend.isDown = true
        for _ in 0..<6 {
            core.inbox.markRead(id("c1", core))
            pass(400_000, core)
        }
        backend.isDown = false
        core.onNetworkReturned()
        run(core)
        XCTAssertEqual(inbox.counted, ["c1 read"])
    }

    func testAnActionWhoseAnswerWasLostIsCountedOnce() {
        let core = openedCore()
        core.inbox.markRead(id("c1", core))
        let handedOver = handOver(core)
        // The system sent it, and the app never hears of that.
        for request in handedOver {
            _ = backend.post(url: request.url, body: request.body, headers: request.headers, authenticated: true)
        }
        pass(2_000, core)
        XCTAssertEqual(inbox.batches.count, 2)
        XCTAssertEqual(inbox.counted, ["c1 read"])
    }

    /// iOS sends these after the app is closed, so they must be there exactly when nothing got through.
    func testWhatIsUnsentIsReadyForTheSystemWhenTheAppClosesOffline() {
        let core = openedCore()
        backend.isDown = true
        core.inbox.markRead(id("c1", core))
        pass(2_000, core)
        let requests = handOver(core)
        XCTAssertEqual(requests.map(\.url.path), ["/api/v1/orgs/pub_test/app-inbox/actions"])
        XCTAssertEqual(requests.first?.headers["X-Arsel-Device-Auth"], secrets.secret)

        core.reset()
        XCTAssertEqual(handOver(core).count, 0)
    }

    func testEveryHandOverGivesBackItsOwnTimeOnce() {
        let core = openedCore()
        var began = 0, ended: [Int] = [], expire: [() -> Void] = [], done: [() -> Void] = []
        func handOver() {
            core.handOverInboxActions(
                begin: { onExpiry in
                    began += 1
                    expire.append(onExpiry)
                    return { [id = began] in ended.append(id) }
                },
                upload: { _, isDone in done.append(isDone) })
        }
        func settle() {
            run(core)
            runMain()
        }
        handOver()
        settle()
        XCTAssertEqual(began, 0, "nothing is unsent")

        core.inbox.markRead(id("c1", core))
        handOver()
        settle()
        handOver()
        settle()
        XCTAssertEqual([began, done.count], [2, 2])
        done[0]()
        XCTAssertEqual(ended, [1], "the second is not done yet")
        expire[1]()
        XCTAssertEqual(ended, [1, 2])
        done[1]()
        expire[0]()
        XCTAssertEqual(ended, [1, 2])

        // Sent by the app itself before its turn came.
        handOver()
        refresh(core)
        settle()
        core.inbox.markRead(id("c2", core))
        handOver()
        core.reset()
        settle()
        XCTAssertEqual(began, 4)
        done.dropFirst(2).forEach { $0() }
        XCTAssertEqual(ended.sorted(), [1, 2, 3, 4])
    }

    func testFlushNowSendsActionsToo() async {
        let core = makeCore()
        core.onForeground()
        await core.flushNow()
        await core.flushNow()
        core.inbox.markRead(id("c1", core))
        await core.flushNow()
        XCTAssertEqual(inbox.counted, ["c1 read"])
    }

    func testMarksOfAFewSecondsAreOneOrTwoRequests() {
        inbox.campaigns = (1...10).map { "c\($0)" }
        let core = openedCore()
        for number in 1...10 {
            core.inbox.markViewed(id("c\(number)", core))
            pass(300, core)
        }
        pass(2_000, core)
        XCTAssertEqual(inbox.batches.count, 2)
        XCTAssertEqual(inbox.counted.count, 10)
    }

    func testMarksThatWaitForTheirRequestOutliveTheApp() {
        inbox.campaigns = (1...10).map { "c\($0)" }
        var core = openedCore()
        core.inbox.snapshot.cards.forEach { core.inbox.markViewed($0.id) }
        XCTAssertEqual(inbox.batches.count, 0)
        let handedOver = handOver(core).map { try! JSONSerialization.jsonObject(with: $0.body) as! [String: Any] }
        XCTAssertEqual(handedOver.map { types($0).count }, [10], "in the background")

        core = openedCore()
        XCTAssertEqual(inbox.counted.count, 10, "at the next start after a kill")
    }

    /// Eleven minutes in which only the inbox gets no answer and tries again at its own pace.
    private func offline(_ core: ArselCore) {
        backend.isDown = true
        pass(3_600_000, core)
        core.onForeground()
        run(core)
        for _ in 0..<660 { pass(1_000, core) }
        backend.isDown = false
    }

    func testALongTimeOfflineHoldsUpNothingOnceThereIsANetwork() {
        for comesBack in [{ $0.onForeground() }, { $0.onNetworkReturned() }] as [(ArselCore) -> Void] {
            directory = tempDirectory()
            let core = openedCore()
            offline(core)
            core.inbox.markRead(id("c1", core))
            let (lists, batches) = (inbox.lists.count, inbox.batches.count)
            pass(2_000, core)
            XCTAssertEqual(inbox.batches.count, batches, "its own pace, as nothing says there is a network")
            comesBack(core)
            run(core)
            XCTAssertEqual([inbox.lists.count, inbox.batches.count], [lists + 1, batches + 1])
        }
    }

    func testALogoutAfterALongTimeOfflineSendsWhatWasDoneAndLoadsTheNextList() {
        let core = openedCore()
        offline(core)
        core.inbox.markRead(id("c1", core))
        core.reset()
        run(core)
        XCTAssertEqual(inbox.counted, ["c1 read"])
        XCTAssertEqual(campaigns(core), ["c1", "c2"])
        XCTAssertEqual(core.inbox.snapshot.unreadCount, 2)
    }

    // MARK: Whose list

    func testTheFirstLoginKeepsTheListAndAsksAgain() {
        let core = openedCore()
        core.inbox.markRead(id("c1", core))
        inbox.campaigns = ["c3", "c1", "c2"]
        core.identify(externalId: "A")
        XCTAssertEqual(campaigns(core), ["c1", "c2"])
        run(core)
        pass(6_000, core)
        XCTAssertEqual(campaigns(core), ["c3", "c1", "c2"])
        XCTAssertEqual(core.inbox.snapshot.unreadCount, 2)
        let calls = inbox.lists.count
        core.identify(externalId: "A")
        run(core)
        pass(6_000, core)
        XCTAssertEqual(inbox.lists.count, calls, "the same person again is no reason to ask")
    }

    func testTheListIsLoadedAgainOnceTheIdentityWasAccepted() {
        for restarts in [false, true] {
            directory = tempDirectory()
            inbox.campaigns = ["c1"]
            var core = openedCore()
            core.identify(externalId: "A")
            run(core)
            pass(6_000, core)
            core.identify(externalId: "B")
            run(core)
            XCTAssertEqual(campaigns(core), ["c1"], "asked for as soon as the device is registered")
            inbox.campaigns = ["c2"]
            if restarts {
                timers = []
                core = makeCore()
                run(core)
            }
            pass(6_000, core)
            XCTAssertEqual(campaigns(core), ["c2"], "restarts: \(restarts)")
            let calls = inbox.lists.count
            pass(60_000, core)
            core.onForeground()
            run(core)
            XCTAssertEqual(inbox.lists.count, calls, "once")
        }
    }

    func testALoginAfterAnEmailAloneLoadsTheListAgain() {
        let core = openedCore()
        core.identify(email: "a@example.test")
        run(core)
        pass(6_000, core)
        let calls = inbox.lists.count
        core.identify(externalId: "A")
        run(core)
        pass(6_000, core)
        XCTAssertEqual(inbox.lists.count, calls + 1)
    }

    func testTheRepairAfterAnUpdateEmptiesTheListAndLoadsItAgain() throws {
        _ = openedCore()
        XCTAssertTrue(savedFile.contains("Title c1"))
        let state = directory.appendingPathComponent("state.json")
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as! [String: Any]
        json["schemaVersion"] = 2
        json["externalId"] = "B"
        try JSONSerialization.data(withJSONObject: json).write(to: state)
        backend.isDown = true
        timers = []
        let core = makeCore()
        XCTAssertNotEqual(core.anonymousId, json["anonymousId"] as? String)
        XCTAssertEqual(core.inbox.snapshot, .empty)
        run(core)

        backend.isDown = false
        nowMs += 600_000
        core.onForeground()
        run(core)
        inbox.campaigns = ["c2"]
        pass(6_000, core)
        XCTAssertEqual(campaigns(core), ["c2"])
        XCTAssertEqual(inbox.lists.last?.headers["X-Arsel-Anonymous-ID"], core.anonymousId)
    }

    func testAFirstLoginKeepsTheListWhenTheAppEndsBeforeItIsSaved() throws {
        let core = openedCore()
        let isSending = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        backend.onRequest = { [backend] _ in
            backend.onRequest = nil
            isSending.signal()
            _ = release.wait(timeout: .now() + 30)
        }
        core.track("slow")
        XCTAssertEqual(isSending.wait(timeout: .now() + 30), .success)
        core.identify(externalId: "A")
        let left = tempDirectory().appendingPathComponent("left")
        try FileManager.default.copyItem(at: directory, to: left)
        release.signal()
        run(core)

        directory = left
        let next = makeCore()
        XCTAssertEqual(campaigns(next), ["c1", "c2"])
        XCTAssertTrue(next.diagnostics().hasAssertedIdentity)
    }

    func testLogoutAndAnotherPersonEmptyTheListAtOnceEvenOffline() throws {
        for change in [{ $0.reset() }, { $0.identify(externalId: "B") }] as [(ArselCore) -> Void] {
            directory = tempDirectory()
            backend.isDown = false
            let core = openedCore()
            core.identify(externalId: "A")
            run(core)
            core.inbox.markRead(id("c1", core))
            XCTAssertTrue(savedFile.contains("Title c1"))
            let actionsBefore = inbox.batches.count

            backend.isDown = true
            change(core)
            XCTAssertEqual(core.inbox.snapshot, .empty)
            XCTAssertFalse(savedFile.contains("Title"), "gone from the disk too")
            run(core)
            XCTAssertEqual(try listAfterARestart(), .empty)

            backend.isDown = false
            pass(600_000, core)
            core.onForeground()
            run(core)
            XCTAssertEqual(campaigns(core), ["c1", "c2"])
            XCTAssertEqual(core.inbox.snapshot.unreadCount, 2, "a list of their own")
            XCTAssertTrue(core.inbox.snapshot.cards.allSatisfy { $0.id.hasSuffix(core.anonymousId) })
            XCTAssertEqual(inbox.batches.count, actionsBefore, "the last person's read is not sent as theirs")
        }
    }

    func testAnAnswerThatArrivesAfterTheLogoutIsDropped() throws {
        let core = openedCore()
        inbox.campaigns = ["c1", "c2", "c3"]
        backend.onRequest = { [backend] path in
            guard path.hasSuffix("/messages") else { return }
            // The core is still waiting for this answer when the logout comes. Nothing may replace a list
            // that gets through.
            backend.onRequest = nil
            backend.refusesRegistration = true
            core.reset()
        }
        XCTAssertFalse(refresh(core))
        XCTAssertEqual(core.inbox.snapshot, .empty)
        XCTAssertFalse(savedFile.contains("Title"))
        XCTAssertEqual(try listAfterARestart(), .empty)
    }

    func testWhatWasUnsentAtTheLogoutGoesOutBeforeTheDeviceMovesOn() {
        let core = openedCore()
        var calls: [String] = []
        core.inbox.markRead(id("c1", core))
        backend.onRequest = { calls.append(String($0.split(separator: "/").last!)) }
        core.reset()
        run(core)
        XCTAssertEqual(inbox.counted, ["c1 read"])
        XCTAssertEqual(calls.filter { ["actions", "subscriptions", "messages"].contains($0) },
                       ["actions", "subscriptions", "messages"])
        XCTAssertEqual(core.inbox.snapshot.unreadCount, 2)
    }

    /// Runs `change` while the next request waits for its answer.
    private func whileBusy(_ core: ArselCore, _ change: () -> Void) {
        let isSending = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        backend.onRequest = { [backend] _ in
            backend.onRequest = nil
            isSending.signal()
            _ = release.wait(timeout: .now() + 30)
        }
        core.track("slow")
        XCTAssertEqual(isSending.wait(timeout: .now() + 30), .success)
        change()
        release.signal()
        run(core)
    }

    func testWhatWasUnsentGoesOutAlsoAfterTwoLogoutsInARow() {
        let core = openedCore()
        let owner = core.anonymousId
        core.inbox.markRead(id("c1", core))
        whileBusy(core) {
            core.reset()
            core.reset()
        }
        XCTAssertEqual(inbox.counted, ["c1 read"])
        XCTAssertEqual(inbox.actionHeaders.map { $0["X-Arsel-Anonymous-ID"] }, [owner])
    }

    /// The action's own send is queued already and runs between the change of person and what follows it.
    func testAnActionIsSentAsWhoMadeItWhenItsOwnSendComesAfterTheLogout() {
        for change in [{ $0.reset() }, { $0.identify(externalId: "B") }] as [(ArselCore) -> Void] {
            directory = tempDirectory()
            let core = openedCore()
            core.identify(externalId: "A")
            run(core)
            let owner = core.anonymousId, sent = inbox.counted.count
            core.inbox.markRead(id("c1", core))
            whileBusy(core) {
                fire(after: 2_000)
                change(core)
            }
            XCTAssertEqual(inbox.counted.count, sent + 1)
            XCTAssertEqual(inbox.actionHeaders.dropFirst(sent).map { $0["X-Arsel-Anonymous-ID"] }, [owner])
        }
    }

    #if canImport(Darwin)
    func testARefreshRunsAtThePriorityOfSomethingTheUserWaitsFor() {
        let core = openedCore()
        var priority = QOS_CLASS_UNSPECIFIED
        backend.onRequest = { if $0.hasSuffix("/messages") { priority = qos_class_self() } }
        refresh(core)
        backend.onRequest = nil
        XCTAssertGreaterThanOrEqual(priority.rawValue, QOS_CLASS_USER_INITIATED.rawValue)
    }
    #endif

    func testARefreshAfterAChangeOfPersonDoesNotShareTheLastPersonsAnswer() {
        let core = openedCore()
        final class Answers: @unchecked Sendable { var next: Bool? }
        let answers = Answers()
        whileBusy(core) {
            core.refreshInbox { _ in }
            core.reset()
            core.refreshInbox { answers.next = $0 }
        }
        XCTAssertEqual(answers.next, true)
        XCTAssertEqual(campaigns(core), ["c1", "c2"])
    }

    func testRefreshesMadeWhileOneIsWaitingAreOneCall() {
        let core = openedCore()
        let calls = inbox.lists.count
        final class Answers: @unchecked Sendable { var all: [Bool] = [] }
        let answers = Answers()
        whileBusy(core) { for _ in 0..<3 { core.refreshInbox { answers.all.append($0) } } }
        XCTAssertEqual(answers.all, [true, true, true])
        XCTAssertEqual(inbox.lists.count, calls + 1)
    }

    func testAChangeOfPersonIsSavedBeforeTheUnsentActionsGoOut() throws {
        let changes: [(next: String?, make: (ArselCore) -> Void)] = [
            (nil, { $0.reset() }), ("B", { $0.identify(externalId: "B") }),
        ]
        for change in changes {
            directory = tempDirectory()
            let core = openedCore()
            core.identify(externalId: "A")
            run(core)
            core.inbox.markRead(id("c1", core))
            let isSending = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            backend.onRequest = { [backend] path in
                guard path.hasSuffix("/actions") else { return }
                backend.onRequest = nil
                isSending.signal()
                _ = release.wait(timeout: .now() + 30)
            }
            let before = core.anonymousId
            change.make(core)
            XCTAssertEqual(isSending.wait(timeout: .now() + 30), .success)
            // What an app killed at this moment leaves behind.
            let left = tempDirectory().appendingPathComponent("left")
            try FileManager.default.copyItem(at: directory, to: left)
            release.signal()
            run(core)
            XCTAssertEqual(inbox.actionHeaders.last?["X-Arsel-Anonymous-ID"], before, "sent as who made them")

            XCTAssertFalse(FileManager.default.fileExists(
                atPath: left.appendingPathComponent("next-person.json").path), "the state itself was saved")
            let state = StateStore(directory: left, log: quietLog).current
            XCTAssertEqual(state.anonymousId, core.anonymousId)
            XCTAssertEqual(state.externalId, change.next)
            directory = left
            XCTAssertEqual(try listAfterARestart(), .empty)
        }
    }

    func testNothingIsAskedBeforeTheServerHasHeardOfTheLogout() {
        let core = openedCore()
        backend.refusesRegistration = true
        core.reset()
        run(core)
        let calls = inbox.lists.count
        core.onForeground()
        run(core)
        XCTAssertFalse(refresh(core))
        XCTAssertEqual(inbox.lists.count, calls)
    }

    func testAnAnswerForAnotherPersonIsDropped() {
        let core = openedCore()
        core.identify(externalId: "A")
        run(core)
        inbox.campaigns = ["c9"]
        inbox.person = "B"
        XCTAssertFalse(refresh(core))
        XCTAssertEqual(campaigns(core), ["c1", "c2"])
        for person in ["A", NSNull()] as [Any] {
            inbox.person = person
            XCTAssertTrue(refresh(core))
            XCTAssertEqual(campaigns(core), ["c9"])
        }
    }

    func testAnActionAnsweredForAnotherPersonStaysUnsent() {
        let core = openedCore()
        inbox.actionPerson = "B"
        core.inbox.markRead(id("c1", core))
        pass(2_000, core)
        XCTAssertEqual(inbox.batches.count, 1)
        inbox.actionPerson = nil
        pass(3_600_000, core)
        XCTAssertEqual(inbox.batches.count, 2)
    }

    func testAnAppKilledHalfwayThroughALogoutShowsNothingOfTheLastPerson() throws {
        _ = openedCore()
        let state = directory.appendingPathComponent("state.json")
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as! [String: Any]
        json["anonymousId"] = "next"
        try JSONSerialization.data(withJSONObject: json).write(to: state)
        XCTAssertEqual(try listAfterARestart(), .empty)
    }

    func testADamagedFileIsAnEmptyInbox() throws {
        _ = openedCore()
        try Data("{".utf8).write(to: directory.appendingPathComponent("inbox.json"))
        XCTAssertEqual(try listAfterARestart(), .empty)
    }

    // MARK: When to ask

    func testComingBackWithinTheServersIntervalCostsNoCall() {
        let core = openedCore()
        for _ in 0..<50 {
            nowMs += 5_000
            core.onForeground()
            run(core)
        }
        XCTAssertEqual(inbox.lists.count, 1)
        nowMs += 60_000
        core.onForeground()
        run(core)
        XCTAssertEqual(inbox.lists.count, 2)
        XCTAssertNotNil(inbox.lists[1].headers["If-None-Match"])
        XCTAssertEqual(campaigns(core), ["c1", "c2"], "a 304 keeps the list")
        nowMs += 60_000
        core.onForeground()
        run(core)
        XCTAssertEqual(inbox.lists.count, 2, "and counts as a refresh")
    }

    func testAPlanWithoutTheFeatureWaitsAsLongAsTheServerSaysAndRefreshMayAsk() {
        inbox.campaigns = []
        inbox.ttlSeconds = 3_600
        let core = openedCore()
        XCTAssertNotNil(core.inbox.snapshot.lastUpdatedAt)
        inbox.campaigns = ["c1"]
        nowMs += 3_599_000
        core.onForeground()
        run(core)
        XCTAssertEqual(inbox.lists.count, 1)
        XCTAssertTrue(refresh(core))
        XCTAssertEqual(campaigns(core), ["c1"])

        inbox.campaigns = ["c1", "c2"]
        nowMs += 3_600_000
        core.onForeground()
        run(core)
        XCTAssertEqual(campaigns(core), ["c1", "c2"])
    }

    func testAfterA429OnlyRefreshAsksEarlyAndOnlyOnce() {
        var core = openedCore()
        nowMs += 300_000
        inbox.answers = [(429, 120_000)]
        core.onForeground()
        run(core)
        XCTAssertEqual(inbox.lists.count, 2)

        // Not after a restart, a logout, an action or a flush either.
        core = openedCore()
        core.onNetworkReturned()
        core.inbox.markRead(id("c1", core))
        pass(2_000, core)
        let flushed = expectation(description: "flushed")
        Task { [core] in
            await core.flushNow()
            flushed.fulfill()
        }
        wait(for: [flushed], timeout: 30)
        XCTAssertEqual(handOver(core).count, 0)
        core.reset()
        run(core)
        XCTAssertEqual(inbox.lists.count, 2)
        XCTAssertEqual(inbox.batches.count, 0)

        inbox.answers = [(429, 120_000)]
        XCTAssertFalse(refresh(core))
        XCTAssertEqual(inbox.lists.count, 3)
        XCTAssertFalse(refresh(core))
        XCTAssertEqual(inbox.lists.count, 3)

        // The second in a row doubles the wait: four minutes from here.
        pass(239_000, core)
        XCTAssertEqual(inbox.lists.count, 3)
        pass(1_000, core)
        XCTAssertEqual(inbox.lists.count, 4, "asked again by itself")
        XCTAssertEqual(campaigns(core), ["c1", "c2"])
    }

    func testAnEarlyRefreshThatFailsLeavesTheServersWait() {
        for code in [503, CODE_NO_RESPONSE] {
            directory = tempDirectory()
            let core = openedCore()
            nowMs += 3_600_000
            inbox.answers = [(429, 300_000), (code, nil)]
            XCTAssertFalse(refresh(core))
            nowMs += 10_000
            XCTAssertFalse(refresh(core))
            let calls = inbox.lists.count
            core.onNetworkReturned()
            pass(280_000, core)
            XCTAssertEqual(inbox.lists.count, calls, "by itself after \(code)")
            XCTAssertFalse(refresh(core))
            XCTAssertEqual(inbox.lists.count, calls, "a second early try after \(code)")
            pass(10_000, core)
            XCTAssertEqual(inbox.lists.count, calls + 1, "the end of the wait after \(code)")
        }
    }

    func testAWaitTheServerCausedHoldsForEverythingButRefresh() {
        for (code, retryAfterMs) in [(429, 600_000), (503, 600_000), (404, nil)] as [(Int, Int64?)] {
            directory = tempDirectory()
            let core = openedCore()
            nowMs += 3_600_000
            inbox.answers = [(code, retryAfterMs)]
            core.onForeground()
            run(core)
            core.inbox.markRead(id("c1", core))
            pass(2_000, core)
            let calls = inbox.lists.count, batches = inbox.batches.count
            core.onNetworkReturned()
            core.onForeground()
            run(core)
            core.reset()
            run(core)
            XCTAssertEqual([inbox.lists.count, inbox.batches.count], [calls, batches], "after \(code)")
            XCTAssertTrue(refresh(core))
        }
    }

    /// Tries without an answer must not turn a server's wait into a longer one that also holds.
    func testRefreshesWithoutAnAnswerDoNotLengthenTheServersWait() {
        let core = openedCore()
        nowMs += 3_600_000
        inbox.answers = [(503, 600_000)]
        core.onForeground()
        run(core)
        nowMs += 590_000
        backend.isDown = true
        for _ in 0..<10 { XCTAssertFalse(refresh(core)) }
        pass(10_000, core)
        backend.isDown = false
        let calls = inbox.lists.count
        core.onNetworkReturned()
        run(core)
        XCTAssertEqual(inbox.lists.count, calls + 1)
    }

    func testTriesWithoutAnAnswerDoNotCountAsFailuresOfTheServer() {
        for isInServerWait in [false, true] {
            directory = tempDirectory()
            let core = openedCore()
            nowMs += 3_600_000
            if isInServerWait {
                inbox.answers = [(503, 60_000)]
                core.onForeground()
                run(core)
            }
            backend.isDown = true
            for _ in 0..<8 {
                if isInServerWait { refresh(core) } else { core.onForeground() }
                run(core)
            }
            backend.isDown = false
            nowMs += isInServerWait ? 60_000 : 0
            inbox.answers = [(503, nil)]
            core.onForeground()
            run(core)
            let calls = inbox.lists.count
            // The first failure waits up to 7.5 seconds, the second twice that.
            pass(isInServerWait ? 15_000 : 7_500, core)
            XCTAssertEqual(inbox.lists.count, calls + 1, "in a server's wait: \(isInServerWait)")
        }
    }

    func testComingBackDuringAWaitPlansOneTimer() {
        let core = openedCore()
        nowMs += 3_600_000
        inbox.answers = [(503, 600_000)]
        core.onForeground()
        run(core)
        let planned = timers.count
        for _ in 0..<5 {
            nowMs += 1_000
            core.onForeground()
            run(core)
        }
        XCTAssertEqual(timers.count, planned)
    }

    func testAMissingRouteWaitsAnHourAndCostsNeitherTheSecretNorTheActions() {
        let core = openedCore()
        let (installation, secret) = (core.diagnostics().installationId, secrets.secret)
        backend.missingRoute = "/app-inbox/actions"
        core.inbox.markRead(id("c1", core))
        pass(2_000, core)
        backend.missingRoute = nil
        pass(3_500_000, core)
        core.onForeground()
        run(core)
        XCTAssertEqual(inbox.counted, [])
        XCTAssertEqual(core.diagnostics().installationId, installation)
        XCTAssertEqual(secrets.secret, secret)
        pass(200_000, core)
        XCTAssertEqual(inbox.counted, ["c1 read"])
    }

    func testTheLengthOfEveryWait() {
        func wait(_ code: Int, _ retryAfterMs: Int64?, failures: Int = 0, refusals: Int = 0, _ random: Double) -> Int64 {
            InboxEngine.waitMs(
                after: TransportResponse(
                    result: code < 0 ? .retryable : classify(code: code, authenticated: true), code: code, body: nil,
                    retryAfterMs: retryAfterMs),
                failures: failures, refusals: refusals,
                random: { $0.lowerBound + ($0.upperBound - $0.lowerBound) * random })
        }
        XCTAssertEqual(wait(429, 47_000, 1), 47_000, "as it is: it is random already")
        XCTAssertEqual(wait(429, 47_000, refusals: 1, 1), 94_000)
        XCTAssertEqual(wait(429, 300_000, refusals: 9, 1), 3_600_000)
        XCTAssertEqual(wait(429, 7_200_000, 1), 7_200_000)
        XCTAssertEqual(wait(429, nil, 0), 30_000)
        XCTAssertEqual(wait(429, nil, 1), 300_000)
        XCTAssertEqual([0, 1, 2, 20].map { wait(503, nil, failures: $0, 0) }, [5_000, 10_000, 20_000, 3_600_000])
        XCTAssertEqual(wait(CODE_NO_RESPONSE, nil, 1), 7_500)
        XCTAssertEqual(wait(503, 60_000, 0), 60_000)
        XCTAssertEqual(wait(404, nil, 0), 3_600_000)
        XCTAssertEqual(wait(400, nil, 0), 3_600_000)
    }

    func testAClockThatMovesBetweenTwoReadsDoesNoHarm() throws {
        var now: Int64 = 1_000_000, step: Int64 = 0
        let transport = MockTransport()
        transport.responses = [MockTransport.status(503)]
        let engine = InboxEngine(
            directory: directory, owner: "a", transport: transport,
            access: {
                .init(
                    baseUrl: "https://api.example.test", clientKey: "pub_test", installationId: "i", secret: "s",
                    anonymousId: "a", externalId: nil)
            },
            log: quietLog, clock: { defer { now += step }; return now }, wakeUp: { _, _ in }, onMain: { _ in })
        XCTAssertFalse(engine.run())
        let saved = try JSONSerialization.jsonObject(with: Data(savedFile.utf8)) as! [String: Any]
        let end = (saved["waitFromMs"] as! NSNumber).int64Value + (saved["waitMs"] as! NSNumber).int64Value
        (now, step) = (end - 1, 1)
        XCTAssertFalse(engine.run())
    }

    // MARK: The device

    func testADeviceTheServerLostComesBackByItself() {
        for keepsRow in [true, false] {
            directory = tempDirectory()
            secrets.secret = nil
            let core = openedCore()
            let old = core.diagnostics().installationId!
            backend.secrets[old] = keepsRow ? "another" : nil
            nowMs += 300_000
            core.onForeground()
            run(core)
            XCTAssertEqual(core.diagnostics().installationId == old, !keepsRow)
            XCTAssertEqual(secrets.secret, "secret-of-\(core.diagnostics().installationId!)")
            XCTAssertEqual(campaigns(core), ["c1", "c2"])
            XCTAssertTrue(core.inbox.snapshot.cards.allSatisfy { $0.id.contains(core.diagnostics().installationId!) })
        }
    }

    func testAServerThatRefusesEveryDeviceIsAskedAtTheDevicesOwnPace() {
        let core = openedCore()
        backend.refusesDevices = true
        var calls = 0
        backend.onRequest = { if !$0.hasSuffix("/in-app/bundle") { calls += 1 } }
        for _ in 0..<360 {
            core.onForeground()
            pass(10_000, core)
        }
        XCTAssertLessThanOrEqual(calls, 60)
        backend.refusesDevices = false
        inbox.campaigns = ["c3"]
        pass(3_600_000, core)
        core.onForeground()
        run(core)
        XCTAssertEqual(campaigns(core), ["c3"])
    }

    /// The second call of the repair gets no answer.
    func testARepairThatFailedHalfwayIsTriedAgain() {
        for repairs in [{ $0.onForeground() }, { _ = self.refresh($0) }] as [(ArselCore) -> Void] {
            directory = tempDirectory()
            secrets.secret = nil
            inbox.campaigns = ["c1"]
            let core = openedCore()
            backend.secrets[core.diagnostics().installationId!] = "another"
            var registrations = 0
            backend.onRequest = { [backend] path in
                guard path.hasSuffix("/push/subscriptions") else { return }
                registrations += 1
                if registrations == 2 { backend.isDown = true }
            }
            nowMs += 300_000
            core.onForeground()
            run(core)
            XCTAssertEqual(registrations, 2)

            backend.onRequest = nil
            backend.isDown = false
            inbox.campaigns = ["c9"]
            nowMs += 3_600_000
            repairs(core)
            run(core)
            XCTAssertEqual(campaigns(core), ["c9"])
        }
    }

    func testTheInboxWorksWithPushOffAndAfterAnOptOut() {
        for optsOut in [false, true] {
            directory = tempDirectory()
            secrets.secret = nil
            backend.hasPushOff = true
            let core = makeCore()
            if optsOut { core.optOut() }
            core.setPushToken("aa", vendor: .apns)
            core.onForeground()
            run(core)
            XCTAssertEqual(campaigns(core), ["c1", "c2"])
            core.reset()
            run(core)
            XCTAssertEqual(campaigns(core), ["c1", "c2"])
        }
        XCTAssertEqual(backend.sent("/push/subscriptions/unsubscribe").count, 1)
    }

    func testAnUpgradedPhoneRegistersBeforeItAsks() throws {
        for opensInboxOnly in [false, true] {
            directory = tempDirectory()
            try Data(#"{"schemaVersion":2,"installationId":"i","anonymousId":"a","pushToken":"aa","pushVendor":"apns","installReported":true,"lastRegisteredFingerprint":"old"}"#.utf8)
                .write(to: directory.appendingPathComponent("state.json"))
            backend.secrets["i"] = "good"
            secrets.secret = "good"
            var calls: [String] = []
            backend.onRequest = { calls.append(String($0.split(separator: "/").last!)) }
            let core = makeCore()
            // As an older version did: a report of the permission, and nothing about who uses the phone.
            core.setEnablementStatus(.denied)
            if opensInboxOnly { refresh(core) } else { core.onForeground() }
            run(core)
            XCTAssertEqual(
                calls.filter { ["subscriptions", "messages"].contains($0) }, ["subscriptions", "messages"])
            XCTAssertEqual(campaigns(core), ["c1", "c2"])

            // Whatever makes it register again later, the list stays the same one.
            core.inbox.markRead(id("c1", core))
            core.inbox.delete(id("c2", core))
            pass(2_000, core)
            core.setPushToken(opensInboxOnly ? "bb" : "cc", vendor: .apns)
            run(core)
            XCTAssertEqual(calls.filter { $0 == "subscriptions" }.count, 2)
            XCTAssertTrue(refresh(core))
            XCTAssertEqual(campaigns(core), ["c1"])
            XCTAssertEqual(core.inbox.snapshot.unreadCount, 0)
            backend.onRequest = nil
            inbox.forget()
        }
    }

    func testRefreshOnTheFirstStartRegistersAndLoads() {
        let core = makeCore()
        XCTAssertTrue(refresh(core))
        XCTAssertEqual(campaigns(core), ["c1", "c2"])
        XCTAssertEqual(inbox.lists.count, 1)
    }

    // MARK: Listeners

    private final class Recorder { var seen: [ArselInboxSnapshot] = [] }

    func testAListenerHearsTheListOnceAndThenEveryChange() {
        let core = openedCore()
        let recorder = Recorder()
        let listener = core.inbox.addListener { recorder.seen.append($0) }
        runMain()
        XCTAssertEqual(recorder.seen.map(\.unreadCount), [2])

        core.inbox.markRead(id("c1", core))
        runMain()
        XCTAssertEqual(recorder.seen.map(\.unreadCount), [2, 1])
        core.inbox.markViewed(id("c2", core))
        pass(2_000, core)
        runMain()
        XCTAssertEqual(recorder.seen.count, 2, "nothing the app can see has changed")

        backend.isDown = true // or the next list can arrive before the check
        core.reset()
        runMain()
        XCTAssertEqual(recorder.seen.last, .empty)

        core.inbox.removeListener(listener)
        run(core)
        runMain()
        XCTAssertEqual(recorder.seen.count, 3)
    }

    func testAListenerHearsOnForegroundThatACardExpired() {
        inbox.campaigns = ["c1"]
        inbox.serverTimeMs = nowMs
        inbox.extra["c1"] = ["expiresAt": InAppParser.isoTimestamp(nowMs + 60_000)]
        let core = openedCore()
        let recorder = Recorder()
        core.inbox.addListener { recorder.seen.append($0) }
        runMain()
        nowMs += 61_000
        core.onForeground()
        run(core)
        runMain()
        XCTAssertEqual(recorder.seen.map(\.cards.count), [1, 0])
        XCTAssertEqual(inbox.lists.count, 1, "the list itself is not due yet")
    }

    func testAListenerDoesNotHearOfARefreshThatChangesNothing() {
        inbox.campaigns = []
        let core = makeCore()
        let recorder = Recorder()
        core.inbox.addListener { recorder.seen.append($0) }
        runMain()
        core.onForeground()
        run(core)
        runMain()
        XCTAssertEqual(recorder.seen.map { $0.lastUpdatedAt == nil }, [true, false], "the first list, though empty")

        inbox.campaigns = ["c1"]
        for (category, count) in [("news", 3), ("news", 3), ("offers", 4)] {
            inbox.extra["c1"] = ["category": category]
            nowMs += 1_000
            refresh(core)
            runMain()
            XCTAssertEqual(recorder.seen.count, count)
            XCTAssertEqual(recorder.seen.last?.cards.first?.category, category)
        }
    }

    func testAnInboxAndListenersTakenBeforeInitializeComeAlive() {
        _ = openedCore()
        let kept = ArselInbox(), heard = Recorder(), removed = Recorder()
        kept.addListener { heard.seen.append($0) }
        kept.removeListener(kept.addListener { removed.seen.append($0) })
        XCTAssertEqual(kept.snapshot, .empty)

        let core = ArselCore(
            config: ArselConfig(clientKey: "pub_test", baseUrl: "https://api.example.test", logLevel: .none),
            directory: directory, inbox: kept, transport: backend, secrets: secrets, clock: { self.nowMs },
            onMain: { self.onMain.append($0) })
        XCTAssertTrue(core.inbox === kept)
        runMain()
        XCTAssertEqual(kept.snapshot.cards.count, 2)
        XCTAssertEqual(heard.seen.map(\.unreadCount), [2])
        XCTAssertEqual(removed.seen.count, 0)
        XCTAssertTrue(Arsel.inbox === Arsel.inbox)
    }

    func testListenersRunOnTheMainThread() {
        let core = ArselCore(
            config: ArselConfig(clientKey: "pub_test", baseUrl: "https://api.example.test", logLevel: .none),
            directory: directory, transport: backend, secrets: secrets)
        let called = expectation(description: "called")
        DispatchQueue.global().async {
            core.inbox.addListener { _ in
                XCTAssertTrue(Thread.isMainThread)
                called.fulfill()
            }
        }
        wait(for: [called], timeout: 30)
    }

    func testBeforeInitializeTheInboxIsEmptyAndEveryCallDoesNothing() async {
        let inbox = Arsel.inbox
        XCTAssertEqual(inbox.snapshot, .empty)
        inbox.markViewed("x")
        inbox.markRead("x")
        inbox.markClicked("x")
        inbox.delete("x")
        inbox.removeListener(inbox.addListener { _ in XCTFail("nothing to hear") })
        let isCurrent = await inbox.refresh()
        XCTAssertFalse(isCurrent)
    }
}
