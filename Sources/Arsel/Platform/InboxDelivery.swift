import Foundation
#if canImport(Network)
import Network
#endif
#if canImport(UIKit)
import UIKit
#endif

#if canImport(Network)
private var networkWatcher: NetworkWatcher?
#endif
#if canImport(UIKit)
private var inboxUploader: InboxUploader?
#endif

extension Arsel {
    /// Sends what the user did to a card as soon as there is a network again, with the app open or closed.
    static func keepInboxInStep(_ core: ArselCore) {
        #if canImport(Network)
        networkWatcher = NetworkWatcher { [weak core] in core?.onNetworkReturned() }
        #endif
        #if canImport(UIKit)
        let uploader = InboxUploader(timeout: core.config.networkTimeout)
        inboxUploader = uploader
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak core] _ in
            guard let core else { return }
            MainActor.assumeIsolated { uploader.handOver(from: core) }
        }
        #endif
    }
}

#if canImport(Network)
private final class NetworkWatcher: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    /// Used on the monitor's queue only.
    private var wasOffline = false

    init(onReturn: @escaping () -> Void) {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let isOffline = path.status != .satisfied
            if self.wasOffline, !isOffline { onReturn() }
            self.wasOffline = isOffline
        }
        monitor.start(queue: DispatchQueue(label: "sa.arsel.push.network", qos: .utility))
    }
}
#endif

#if canImport(UIKit)
/// Hands unsent actions to the system when the app goes to the background. iOS then sends them once there is
/// a network, also after it has ended the app, though not after the user has swiped it away.
///
/// Nobody waits for the answer: the actions stay on the phone as unsent and go out again at the next start,
/// and the server counts each one once.
private final class InboxUploader: @unchecked Sendable {
    private let session: URLSession
    @MainActor private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    init(timeout: TimeInterval) {
        let bundleId = Bundle.main.bundleIdentifier ?? "app"
        let config = URLSessionConfiguration.background(withIdentifier: "sa.arsel.push.inbox.\(bundleId)")
        // Nothing to do on an answer, so the app is not started for one.
        config.sessionSendsLaunchEvents = false
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = 24 * 60 * 60
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        self.session = URLSession(configuration: config)
    }

    @MainActor func handOver(from core: ArselCore) {
        // The queue may be busy with a request, and the app is suspended in a moment.
        backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
        core.unsentInboxRequests { [weak self] requests in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.upload(requests) }
            }
        }
    }

    @MainActor private func upload(_ requests: [InboxEngine.Request]) {
        // The last hand-over is part of this one.
        session.getAllTasks { [weak self, session] tasks in
            tasks.forEach { $0.cancel() }
            for (index, request) in requests.enumerated() {
                // A background upload reads its body from a file, which the system keeps a hold on.
                let file = FileManager.default.temporaryDirectory
                    .appendingPathComponent("arsel-inbox-\(index).json")
                guard (try? request.body.write(to: file, options: .atomic)) != nil else { continue }
                session.uploadTask(with: request.urlRequest, fromFile: file).resume()
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.end() }
            }
        }
    }

    @MainActor private func end() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}

private extension InboxEngine.Request {
    var urlRequest: URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Wire.sdkHeaderValue, forHTTPHeaderField: Wire.sdkHeader)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }
}
#endif
