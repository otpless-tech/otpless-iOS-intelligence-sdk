import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Runs monitoring checks while `/di/config` has `monitoring: true`:
/// - FOREGROUND: each time the app comes to the foreground (and at start if it is already there), if enabled.
/// - HEARTBEAT: every `triggers.heartbeatSeconds` while the app is in the foreground, if enabled.
///
/// When the app goes to the background all of it stops at once: the heartbeat, and any check still in flight.
/// Config is re-read (from `loadConfig`, cached until its `exp`) on every event, so a config change takes effect
/// without a restart. Only one check runs at a time, and checks closer together than `debounceSeconds` are skipped.
/// Main-actor bound: lifecycle notifications and the foreground task are touched on the main thread only.
@MainActor
internal final class ProtectMonitor {

    private let loadConfig: @Sendable () async -> DiConfig?
    private let check: @Sendable (MonitoringTrigger, DiConfig) async -> Void
    private let clock: @Sendable () -> Int64
    private let isInForeground: @MainActor () -> Bool
    private let checkGate = CheckGate()

    private var started = false
    private var inForeground = false
    // All monitoring work for the current foreground stay: the FOREGROUND check, then the heartbeat loop.
    // Cancelled as soon as the app goes to the background, so nothing (not even an in-flight check) runs there.
    private var foregroundTask: Task<Void, Never>?
    // Wakes a heartbeat that is waiting, so it re-reads the config at once (a fresh one arrived).
    private let configChanged = WakeSignal()
    private var observers: [NSObjectProtocol] = []

    init(
        loadConfig: @escaping @Sendable () async -> DiConfig?,
        check: @escaping @Sendable (MonitoringTrigger, DiConfig) async -> Void,
        clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        isInForeground: @escaping @MainActor () -> Bool = ProtectMonitor.appIsInForeground
    ) {
        self.loadConfig = loadConfig
        self.check = check
        self.clock = clock
        self.isInForeground = isInForeground
    }

    /// It may run well after launch, so the app may already be in the background: then nothing runs until the next
    /// return to the foreground. Returns true if this call started monitoring, false if it was already started.
    @discardableResult
    func start() -> Bool {
        if started { return false }
        started = true
        #if canImport(UIKit)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.onForeground() }
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.onBackground() }
        })
        #endif
        if isInForeground() { onForeground() }
        return true
    }

    /// A fresh config arrived: the work of this foreground stay follows it. A waiting heartbeat re-reads the config
    /// at once; if nothing is running, the heartbeat starts when the new config has it on. No new FOREGROUND check:
    /// that one already ran for this stay. In the background nothing happens; the next foreground reads it anyway.
    func onConfigChanged() {
        guard started, inForeground else { return }
        if foregroundTask != nil, currentTaskRunning {
            configChanged.fire()
            return
        }
        foregroundTask = makeTask { monitor in await monitor.runHeartbeat() }
    }

    /// The app came to the foreground: FOREGROUND check, then the heartbeat, in one task `onBackground` cancels.
    func onForeground() {
        inForeground = true
        foregroundTask?.cancel()
        foregroundTask = makeTask { monitor in
            guard let config = await monitor.loadConfig() else { return }
            if MonitoringPolicy.isEnabled(config, .FOREGROUND) {
                await monitor.runCheck(.FOREGROUND, config)
                if Task.isCancelled { return }
            }
            // A fresh config may have arrived during the check (onConfigChanged only woke this task then), so the
            // heartbeat follows the latest config, not the one the check started with.
            let current = await monitor.loadConfig() ?? config
            if MonitoringPolicy.isEnabled(current, .HEARTBEAT) { await monitor.runHeartbeat() }
        }
    }

    /// The app went to the background: stops the heartbeat and cancels any check still running.
    func onBackground() {
        inForeground = false
        foregroundTask?.cancel()
        foregroundTask = nil
    }

    // MARK: - Work

    private var taskGeneration = 0
    private var currentTaskRunning = false

    private func makeTask(_ body: @escaping @MainActor (ProtectMonitor) async -> Void) -> Task<Void, Never> {
        taskGeneration += 1
        let generation = taskGeneration
        currentTaskRunning = true
        return Task { @MainActor [weak self] in
            guard let self = self else { return }
            await body(self)
            if self.taskGeneration == generation { self.currentTaskRunning = false }
        }
    }

    private func runHeartbeat() async {
        while !Task.isCancelled {
            guard let config = await loadConfig(), MonitoringPolicy.isEnabled(config, .HEARTBEAT) else { return }
            // Waits one interval, or less if a fresh config arrives: then starts over with it.
            if await configChanged.wait(seconds: config.heartbeatSeconds) { continue }
            if Task.isCancelled { return }
            // Config may have changed during the wait.
            guard let current = await loadConfig(), MonitoringPolicy.isEnabled(current, .HEARTBEAT) else { return }
            await runCheck(.HEARTBEAT, current)
        }
    }

    private func runCheck(_ trigger: MonitoringTrigger, _ config: DiConfig) async {
        guard checkGate.tryBegin(now: clock(), config: config) else { return }
        defer { checkGate.end() }
        await check(trigger, config)
    }

    static func appIsInForeground() -> Bool {
        #if canImport(UIKit)
        return UIApplication.shared.applicationState != .background
        #else
        return true
        #endif
    }
}

/// One check at a time, and none closer than `debounceSeconds` to the last one.
private final class CheckGate: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var lastCheckAt: Int64 = 0

    func tryBegin(now: Int64, config: DiConfig) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if running || MonitoringPolicy.isDebounced(now: now, lastCheckAt: lastCheckAt, config: config) { return false }
        running = true
        lastCheckAt = now
        return true
    }

    func end() {
        lock.lock(); running = false; lock.unlock()
    }
}

/// Pure decisions for `ProtectMonitor`, kept apart so they are unit-tested.
internal enum MonitoringPolicy {

    /// Whether `trigger` should run: monitoring is on and the trigger is in `triggers.enabled`.
    static func isEnabled(_ config: DiConfig, _ trigger: MonitoringTrigger) -> Bool {
        config.monitoringEnabled && config.enabledTriggers.contains(trigger)
    }

    /// True if the last check started less than `debounceSeconds` before `now` (millis).
    static func isDebounced(now: Int64, lastCheckAt: Int64, config: DiConfig) -> Bool {
        lastCheckAt > 0 && now - lastCheckAt < Int64(config.debounceSeconds) * 1000
    }
}
