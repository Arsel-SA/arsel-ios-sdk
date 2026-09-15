import XCTest
@testable import Arsel

#if canImport(UserNotifications) && canImport(ObjectiveC)
import ObjectiveC
import UserNotifications

/// The class patching behind `automaticPushTracking`.
///
/// The centre-level hook needs `UNUserNotificationCenter.current()`, which traps without an app host
/// (see `PlatformNotificationsTests`), and real responses cannot be constructed. So these call the
/// patched selectors directly with stand-in arguments. Patching is permanent for the process, which is
/// why every test owns its classes.
final class NotificationDelegatePatcherTests: XCTestCase {
    private typealias DelegateIMP = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> Void

    private var responses: [AnyObject] = []
    private var foregrounds: [AnyObject] = []

    private func makePatcher() -> NotificationDelegatePatcher {
        NotificationDelegatePatcher(
            onResponse: { [unowned self] in self.responses.append($0) },
            onForeground: { [unowned self] in self.foregrounds.append($0) })
    }

    private func invoke(_ selector: Selector, on host: NSObject, payload: AnyObject, completion: AnyObject) {
        guard let imp = class_getMethodImplementation(object_getClass(host), selector) else {
            return XCTFail("no implementation for \(selector)")
        }
        unsafeBitCast(imp, to: DelegateIMP.self)(host, selector, NSObject(), payload, completion)
    }

    private func tap(_ host: NSObject, payload: AnyObject = NSObject()) -> Int {
        var completed = 0
        let done: @convention(block) () -> Void = { completed += 1 }
        invoke(NotificationDelegatePatcher.didReceiveSelector, on: host, payload: payload, completion: done as AnyObject)
        return completed
    }

    func testWrapsImplementedMethodsReportingOnceThenRunningTheHost() {
        let host = ImplementsBoth()
        makePatcher().patch(ImplementsBoth.self)

        let response = NSObject()
        XCTAssertEqual(tap(host, payload: response), 1)
        XCTAssertEqual(responses.count, 1)
        XCTAssertTrue(responses.first === response)
        XCTAssertEqual(host.didReceiveCalls, 1)

        var presented = 0
        let present: @convention(block) (UNNotificationPresentationOptions) -> Void = { _ in presented += 1 }
        let notification = NSObject()
        invoke(NotificationDelegatePatcher.willPresentSelector, on: host,
               payload: notification, completion: present as AnyObject)
        XCTAssertEqual(foregrounds.count, 1)
        XCTAssertTrue(foregrounds.first === notification)
        XCTAssertEqual(host.willPresentCalls, 1)
        XCTAssertEqual(presented, 1)
    }

    func testAddsMissingDidReceiveButNotWillPresent() {
        let host = ImplementsNothing()
        makePatcher().patch(ImplementsNothing.self)

        XCTAssertTrue(host.responds(to: NotificationDelegatePatcher.didReceiveSelector))
        XCTAssertFalse(host.responds(to: NotificationDelegatePatcher.willPresentSelector))
        XCTAssertEqual(tap(host), 1, "the added method must still complete")
        XCTAssertEqual(responses.count, 1)
    }

    func testPatchingTheSameClassTwiceReportsOnce() {
        let patcher = makePatcher()
        patcher.patch(PatchedTwice.self)
        patcher.patch(PatchedTwice.self)

        _ = tap(PatchedTwice())
        XCTAssertEqual(responses.count, 1)
    }

    func testSubclassOfAPatchedClassIsNotWrappedAgain() {
        let patcher = makePatcher()
        patcher.patch(WrappedBase.self)
        patcher.patch(WrappedSub.self)

        let host = WrappedSub()
        _ = tap(host)
        XCTAssertEqual(responses.count, 1)
        XCTAssertEqual(host.didReceiveCalls, 1)
    }

    func testPatchingASubclassLeavesTheSuperclassUntouched() {
        makePatcher().patch(UntouchedChild.self)

        let parent = UntouchedParent()
        _ = tap(parent)
        XCTAssertEqual(responses.count, 0)
        XCTAssertEqual(parent.didReceiveCalls, 1)

        _ = tap(UntouchedChild())
        XCTAssertEqual(responses.count, 1)
    }
}

private class DidReceiveHost: NSObject, UNUserNotificationCenterDelegate {
    var didReceiveCalls = 0

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        didReceiveCalls += 1
        completionHandler()
    }
}

/// Conforms itself rather than subclassing: Swift infers `@objc` only for requirements met in the
/// conforming class, so a `willPresent` added in a subclass would be invisible to the runtime.
private final class ImplementsBoth: NSObject, UNUserNotificationCenterDelegate {
    var didReceiveCalls = 0
    var willPresentCalls = 0

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        didReceiveCalls += 1
        completionHandler()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        willPresentCalls += 1
        completionHandler([])
    }
}

private final class ImplementsNothing: NSObject, UNUserNotificationCenterDelegate {}
private final class PatchedTwice: DidReceiveHost {}
private class WrappedBase: DidReceiveHost {}
private final class WrappedSub: WrappedBase {}
private class UntouchedParent: DidReceiveHost {}
private final class UntouchedChild: UntouchedParent {}
#endif
