import Foundation
#if canImport(UserNotifications) && canImport(ObjectiveC)
import ObjectiveC
import UserNotifications

extension Arsel {
    static func enableAutomaticPushTracking() {
        AutomaticPushTracking.shared.install()
    }
}

/// Reports taps and foreground pushes without host code, by patching whatever object becomes the
/// `UNUserNotificationCenter` delegate — before or after `initialize`, and again on every reassignment.
final class AutomaticPushTracking {
    static let shared = AutomaticPushTracking()

    private typealias SetDelegateIMP = @convention(c) (AnyObject, Selector, AnyObject?) -> Void

    private let patcher = NotificationDelegatePatcher(
        onResponse: { response in
            if let response = response as? UNNotificationResponse {
                Arsel.handleNotificationResponse(response)
            }
        },
        onForeground: { notification in
            if let notification = notification as? UNNotification {
                Arsel.handleForegroundNotification(notification)
            }
        })
    private var installed = false
    /// `UNUserNotificationCenter.delegate` is weak.
    private var fallbackDelegate: FallbackNotificationDelegate?

    func install() {
        guard !installed else { return }
        installed = true
        guard hookSetDelegate() else { return }

        let center = UNUserNotificationCenter.current()
        if let existing = center.delegate {
            // Through the hook, so a delegate set before initialize is patched too.
            center.delegate = existing
        } else {
            let fallback = FallbackNotificationDelegate()
            fallbackDelegate = fallback
            center.delegate = fallback
        }
    }

    private func hookSetDelegate() -> Bool {
        let cls: AnyClass = UNUserNotificationCenter.self
        let selector = NSSelectorFromString("setDelegate:")
        guard let method = class_getInstanceMethod(cls, selector) else {
            print("[arsel] automaticPushTracking: setDelegate: not found — call the notification handlers manually")
            return false
        }
        let original = unsafeBitCast(method_getImplementation(method), to: SetDelegateIMP.self)
        let patcher = self.patcher
        let hook: @convention(block) (AnyObject, AnyObject?) -> Void = { center, delegate in
            if let delegate, let delegateClass = object_getClass(delegate) {
                patcher.patch(delegateClass)
            }
            original(center, selector, delegate)
        }
        let imp = imp_implementationWithBlock(hook)
        if !class_addMethod(cls, selector, imp, method_getTypeEncoding(method)) {
            method_setImplementation(method, imp)
        }
        return true
    }
}

/// Wraps a delegate class's `didReceive` and `willPresent` so each reports to the SDK, then runs the
/// host's own implementation.
final class NotificationDelegatePatcher {
    static let didReceiveSelector = NSSelectorFromString(
        "userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:")
    static let willPresentSelector = NSSelectorFromString(
        "userNotificationCenter:willPresentNotification:withCompletionHandler:")

    /// Completion handlers are forwarded untouched, so they travel as plain objects.
    private typealias DelegateIMP = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> Void
    private typealias DelegateHook = @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?) -> Void
    private typealias AddedDidReceive = @convention(block) (
        AnyObject, AnyObject?, AnyObject?, (@convention(block) () -> Void)?
    ) -> Void

    private let onResponse: (AnyObject) -> Void
    private let onForeground: (AnyObject) -> Void
    private let lock = NSLock()
    private var patchedClasses = Set<ObjectIdentifier>()
    /// A subclass inherits a wrapped method; wrapping it again would report every tap twice.
    private var ownImplementations = Set<IMP>()

    init(onResponse: @escaping (AnyObject) -> Void, onForeground: @escaping (AnyObject) -> Void) {
        self.onResponse = onResponse
        self.onForeground = onForeground
    }

    func patch(_ cls: AnyClass) {
        lock.lock()
        defer { lock.unlock() }
        guard patchedClasses.insert(ObjectIdentifier(cls)).inserted else { return }

        if !wrap(cls, Self.didReceiveSelector, report: onResponse) {
            addDidReceive(to: cls)
        }
        // Not added when missing: without willPresent iOS never shows a foreground push, so nothing was displayed.
        wrap(cls, Self.willPresentSelector, report: onForeground)
    }

    /// False when the class has no implementation to wrap.
    @discardableResult
    private func wrap(_ cls: AnyClass, _ selector: Selector, report: @escaping (AnyObject) -> Void) -> Bool {
        guard let method = class_getInstanceMethod(cls, selector) else { return false }
        let existing = method_getImplementation(method)
        if ownImplementations.contains(existing) { return true }

        let original = unsafeBitCast(existing, to: DelegateIMP.self)
        let hook: DelegateHook = { host, center, payload, completion in
            if let payload { report(payload) }
            original(host, selector, center, payload, completion)
        }
        let imp = imp_implementationWithBlock(hook)
        ownImplementations.insert(imp)
        // Adding succeeds when the method is inherited, which leaves the superclass untouched.
        if !class_addMethod(cls, selector, imp, method_getTypeEncoding(method)) {
            method_setImplementation(method, imp)
        }
        return true
    }

    private func addDidReceive(to cls: AnyClass) {
        let description = protocol_getMethodDescription(
            UNUserNotificationCenterDelegate.self, Self.didReceiveSelector, false, true)
        guard let types = description.types else { return }

        let report = onResponse
        let added: AddedDidReceive = { _, _, response, completion in
            if let response { report(response) }
            completion?()
        }
        let imp = imp_implementationWithBlock(added)
        ownImplementations.insert(imp)
        _ = class_addMethod(cls, Self.didReceiveSelector, imp, types)
    }
}

/// Installed only when the host sets no delegate. Empty on purpose: the patcher adds `didReceive`, and
/// leaving out `willPresent` keeps foreground behaviour identical to having no delegate at all.
final class FallbackNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {}
#else
extension Arsel {
    static func enableAutomaticPushTracking() {}
}
#endif
