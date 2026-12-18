import Foundation

/// Minimal async mutex (FIFO) so a step runs one at a time without blocking a thread.
internal actor AsyncLock {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func lock() async {
        if !locked { locked = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func unlock() {
        if waiters.isEmpty { locked = false } else { waiters.removeFirst().resume() }
    }

    nonisolated func withLock<T>(_ body: () async throws -> T) async rethrows -> T {
        await lock()
        do {
            let value = try await body()
            await unlock()
            return value
        } catch {
            await unlock()
            throw error
        }
    }
}

/// Resumes a continuation exactly once, whichever side gets there first.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// Runs `operation` for at most `ms` milliseconds: nil on timeout, and the operation is cancelled.
internal func withTimeoutOrNil<T>(ms: Int64, _ operation: @escaping @Sendable () async -> T) async -> T? {
    await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
        let once = Once()
        let work = Task {
            let value = await operation()
            if once.claim() { continuation.resume(returning: value) }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(max(ms, 0)) * 1_000_000)
            if once.claim() {
                work.cancel()
                continuation.resume(returning: nil)
            }
        }
    }
}

/// Waits for a shared task's value for at most `ms` milliseconds without cancelling it (others may share it).
internal func awaitValue<T>(_ task: Task<T, Never>, timeoutMs ms: Int64) async -> T? {
    await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
        let once = Once()
        Task {
            let value = await task.value
            if once.claim() { continuation.resume(returning: value) }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(max(ms, 0)) * 1_000_000)
            if once.claim() { continuation.resume(returning: nil) }
        }
    }
}

/// A one-slot wake-up: `fire()` wakes a waiter, or is remembered for the next `wait` if nobody is waiting
/// (like a flow with a buffer of one). Used to wake a waiting heartbeat when a fresh config arrives.
internal final class WakeSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false
    private var generation = 0
    private var waiter: CheckedContinuation<Bool, Never>?

    func fire() {
        lock.lock()
        if let waiter = waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(returning: true)
        } else {
            pending = true
            lock.unlock()
        }
    }

    /// True if fired (now or earlier), false after `seconds` or when the waiting task is cancelled.
    func wait(seconds: Int) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if pending || Task.isCancelled {
                    let fired = pending
                    pending = false
                    lock.unlock()
                    continuation.resume(returning: fired)
                    return
                }
                generation += 1
                let mine = generation
                waiter = continuation
                lock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(max(seconds, 0))) { [weak self] in
                    self?.resumeWaiter(ifGeneration: mine, with: false)
                }
            }
        } onCancel: {
            resumeWaiter(ifGeneration: nil, with: false)
        }
    }

    private func resumeWaiter(ifGeneration expected: Int?, with value: Bool) {
        lock.lock()
        guard let waiter = waiter, expected == nil || expected == generation else {
            lock.unlock()
            return
        }
        self.waiter = nil
        lock.unlock()
        waiter.resume(returning: value)
    }
}

/// Bridges a callback API to async with a value that can be delivered once: by the callback, or by cancellation
/// (with `cancelledValue`), so a caller that times out doesn't keep waiting on a callback that may never come.
internal final class OnceContinuation<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var early: T?
    private var finished = false

    func resume(_ value: T) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        if let continuation = continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: value)
        } else {
            early = value
            lock.unlock()
        }
    }

    func wait(cancelledValue: T, start: @escaping (OnceContinuation<T>) -> Void) async -> T {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
                lock.lock()
                if let early = early {
                    lock.unlock()
                    continuation.resume(returning: early)
                    return
                }
                self.continuation = continuation
                lock.unlock()
                start(self)
            }
        } onCancel: {
            resume(cancelledValue)
        }
    }
}
