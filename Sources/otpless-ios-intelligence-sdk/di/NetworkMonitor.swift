import Foundation
import Network
import OtplessEventIO

/// Whether the device has a usable network path, and a way to wait for one.
internal final class NetworkMonitor: @unchecked Sendable {

    static let shared = NetworkMonitor()

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    // Unknown until the first path update; treated as online so nothing waits on a monitor that hasn't answered.
    private var status: NWPath.Status?
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in self?.update(path.status) }
        monitor.start(queue: DispatchQueue(label: "com.otpless.intelligence.network"))
    }

    var isOnline: Bool {
        lock.lock(); defer { lock.unlock() }
        return status.map { $0 == .satisfied } ?? true
    }

    /// Returns at once when online; otherwise waits until a usable path appears (or the task is cancelled).
    func awaitOnline() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if (status.map { $0 == .satisfied } ?? true) || Task.isCancelled {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters[id] = continuation
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let waiter = waiters.removeValue(forKey: id)
            lock.unlock()
            waiter?.resume()
        }
    }

    private func update(_ newStatus: NWPath.Status) {
        lock.lock()
        status = newStatus
        let ready = newStatus == .satisfied ? Array(waiters.values) : []
        if newStatus == .satisfied { waiters.removeAll() }
        lock.unlock()
        ready.forEach { $0.resume() }
    }

    /// True when `error` (or an underlying error) means the request could not reach the server: no DNS, no route,
    /// connection refused or lost, or any URL error while the device is offline. A server response never is.
    func isNoInternet(_ error: Error) -> Bool {
        let urlErrors = Self.chain(error).compactMap { $0 as? URLError }
        let unreachable: Set<URLError.Code> = [
            .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
            .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff
        ]
        return urlErrors.contains { unreachable.contains($0.code) } || (!urlErrors.isEmpty && !isOnline)
    }

    /// `error` and the errors it wraps (DIError, DeviceKeyError, NSError underlying), at most 10 deep.
    static func chain(_ error: Error) -> [Error] {
        var result: [Error] = []
        var current: Error? = error
        while let next = current, result.count < 10 {
            result.append(next)
            if let di = next as? DIError {
                current = di.underlying
            } else if let key = next as? DeviceKeyError {
                current = key.underlying
            } else if let underlying = (next as NSError).userInfo[NSUnderlyingErrorKey] as? Error {
                current = underlying
            } else {
                current = nil
            }
        }
        return result
    }
}
