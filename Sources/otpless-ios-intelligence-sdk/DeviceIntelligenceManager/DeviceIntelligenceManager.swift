import Foundation
import OtplessEventIO
@_implementationOnly import IdentityFraud

/// Intelligence init and fetch, the v1 intelligence push, and DI phase 1: device setup (device key, bootstrap,
/// config), on-demand `getDI`, and monitoring checks. Port of Android's OtplessDeviceIntelligenceImpl.
internal final class DeviceIntelligenceManager: @unchecked Sendable {

    static let shared = DeviceIntelligenceManager()
    private init() {}

    /// `sdkAction` tracked for a monitoring check reported on the device because the server couldn't be reached.
    private static let sdkActionOfflineMonitor = "OFFLINE_MONITOR"
    /// How long getDI, the v1 push and monitoring wait for the complete device setup once online.
    private static let prepareWaitMs: Int64 = 45_000
    private static let intelligenceInitTimeoutMs: Int64 = 30_000
    /// How long getDI waits for an intelligence init still running before it fetches anyway.
    private static let getDIInitWaitMs: Int64 = 2_000
    /// Most getDI waits in all, from the call to the device check's answer. Past it the server counts as unreachable
    /// (the offline result, or INTELLIGENCE_FETCH), so a login screen never hangs on setup or a slow network.
    private static let getDIDeadlineMs: Int64 = 30_000
    /// Whole intelligence fetch, retries included.
    private static let intelligenceFetchTimeoutMs: Int64 = 20_000

    private let lock = NSLock()
    private var started = false
    private var initTask: Task<Bool, Never>?
    private var intelligenceReady = false
    // The in-progress or succeeded setup run, shared by every caller; a failed run is replaced by the next one.
    private var prepareTask: Task<Result<DiConfig, Error>, Never>?
    private var prepareFinished = false
    private var raspReady = false
    // Set by the host through stopMonitoring(); cleared by getDI. While set, no monitoring check runs.
    private var monitoringStopped = false
    private var monitorCallback: (@Sendable (Result<DIResponse, DIError>) -> Void)?
    // Intelligence options are process-wide, so applying them and fetching run under one lock.
    private let fetchLock = AsyncLock()
    // updateIntelligenceState calls made before the intelligence init started; applied once it has.
    private var pendingStates: [PendingState] = []

    let diConfigUseCase = DiConfigUseCase()
    private let getDIUseCase = GetDIUseCase()
    private let intelligenceDataUseCase = IntelligenceDataSyncUseCase()
    @MainActor private var protectMonitorStorage: ProtectMonitor?

    internal var sdkInitialized: Bool { locked { intelligenceReady } }

    func setMonitorCallback(_ callback: (@Sendable (Result<DIResponse, DIError>) -> Void)?) {
        locked { monitorCallback = callback }
    }

    private var isMonitoringStopped: Bool { locked { monitoringStopped } }

    // MARK: - Initialize

    /// Starts intelligence at once when an earlier launch cached the bootstrap credential (hooking detection lives
    /// in that init), starts monitoring from a saved config, and runs device setup in the background (it waits for
    /// the network offline). `completion` gets the intelligence init result; on a first launch that is after setup
    /// provided the credential, or false if setup did not finish in time.
    internal func initialize(completion: @escaping @Sendable (Bool) -> Void) {
        guard #available(iOS 15.0, *) else {
            completion(false)
            return
        }
        let firstCall: Bool = locked {
            if started { return false }
            started = true
            return true
        }
        guard firstCall else {
            Task { completion(await self.ensureIntelligence() && self.sdkInitialized) }
            return
        }
        diConfigUseCase.onConfigUpdated = { [weak self] config in
            Task { @MainActor in self?.applyFreshConfig(config) }
        }
        if let credential = SecureStore.cachedCredential {
            startIntelligenceInit(clientId: credential.clientId, secret: credential.secret)
        }
        // A later launch has the config saved: monitoring starts from it now, offline too.
        if diConfigUseCase.savedConfig?.monitoringEnabled == true {
            Task { @MainActor in self.monitor().start() }
        }
        let prepare = startPrepare()
        Task {
            if !self.hasIntelligenceInitStarted {
                _ = await awaitValue(prepare, timeoutMs: Self.prepareWaitMs)
            }
            let initialized = await self.ensureIntelligence() && self.sdkInitialized
            completion(initialized)
        }
    }

    private var hasIntelligenceInitStarted: Bool { locked { initTask != nil } }

    /// The one intelligence init (a repeated initAsync is ignored and never answers, so it is never called twice).
    @available(iOS 15.0, *)
    @discardableResult
    private func startIntelligenceInit(clientId: String, secret: String) -> Task<Bool, Never> {
        lock.lock(); defer { lock.unlock() }
        if let existing = initTask { return existing }
        let task = Task<Bool, Never> {
            let options = Options.OptionBuilder()
                .setClientId(clientId)
                .setClientSecret(secret)
                .setEnvironment(.PROD)
                .build()
            let startMs = Self.currentTimeMs()
            let initialized = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                IdentitySDK.getInstance().initAsync(options: options) { continuation.resume(returning: $0) }
                // Calls made before the init started, now that initAsync has been called.
                self.flushPendingStates()
            }
            IntelligenceEvents.initPlayIntelligence(result: initialized, responseTimeMs: Self.currentTimeMs() - startMs)
            self.locked { self.intelligenceReady = initialized }
            return initialized
        }
        initTask = task
        return task
    }

    /// Waits for the intelligence init (or starts it with the bootstrap credential, else the cached one). True once it
    /// has completed, whatever its result: intelligence can be fetched from then on. False only if there is no
    /// credential yet or it does not complete within `timeoutMs`.
    @available(iOS 15.0, *)
    func ensureIntelligence(timeoutMs: Int64 = DeviceIntelligenceManager.intelligenceInitTimeoutMs) async -> Bool {
        var task = locked { initTask }
        if task == nil {
            if let bootstrap = diConfigUseCase.cachedBootstrap {
                task = startIntelligenceInit(clientId: bootstrap.intelligenceClientId, secret: bootstrap.secret)
            } else if let credential = SecureStore.cachedCredential {
                task = startIntelligenceInit(clientId: credential.clientId, secret: credential.secret)
            }
        }
        guard let task = task else { return false }
        return await awaitValue(task, timeoutMs: timeoutMs) != nil
    }

    // MARK: - Device setup

    /// Starts `prepareForRasp` in the background, or returns the run in progress or the one that succeeded. A failed
    /// run (device or server error) is started again only when `restartFailed`, so monitoring doesn't retry it.
    @discardableResult
    private func startPrepare(restartFailed: Bool = true) -> Task<Result<DiConfig, Error>, Never> {
        lock.lock(); defer { lock.unlock() }
        if let existing = prepareTask, !prepareFinished || raspReady || !restartFailed {
            return existing
        }
        prepareFinished = false
        let task = Task<Result<DiConfig, Error>, Never> {
            let result = await self.prepareForRasp()
            self.locked {
                self.prepareFinished = true
                if case .success = result { self.raspReady = true }
            }
            return result
        }
        prepareTask = task
        return task
    }

    /// Complete setup (`DiConfigUseCase.prepare`: device key, bootstrap, config), then intelligence, then
    /// monitoring if the config has it on. Setup waits for the network instead of failing offline.
    private func prepareForRasp() async -> Result<DiConfig, Error> {
        do {
            let config = try await diConfigUseCase.prepare()
            if #available(iOS 15.0, *), !(await ensureIntelligence()) {
                OTPlessLogger.log("intelligence init did not complete in time", level: .error)
            }
            if config.monitoringEnabled {
                // Not awaited: getDI must not wait for the main thread.
                Task { @MainActor in self.monitor().start() }
            }
            return .success(config)
        } catch {
            OTPlessLogger.log("device setup failed: \(error.localizedDescription)", level: .error)
            // Monitoring can't run without device setup; tell the host app unless monitoring is known to be off.
            if !(error is CancellationError), diConfigUseCase.knownConfig?.monitoringEnabled != false {
                reportMonitoringTerminated(error as? DIError ?? DIError(
                    step: .BOOTSTRAP, message: "Device setup failed: \(error.localizedDescription)", underlying: error
                ))
            }
            return .failure(error)
        }
    }

    /// For getDI: the complete setup, started again if the last run failed. Offline, waits for the internet at most
    /// the config's `getDiTimeoutMs`, and fails at once when there is no config yet; then waits at most
    /// `timeoutMs` for the run. Throws `DIError` (NETWORK) when either runs out; the run itself carries on.
    private func awaitPrepared(timeoutMs: Int64 = prepareWaitMs) async throws {
        let network = NetworkMonitor.shared
        if !network.isOnline {
            guard let configWaitMs = diConfigUseCase.knownConfig?.getDiTimeoutMs else {
                throw DIError(step: .NETWORK, message: "No internet connection")
            }
            let waitMs = min(configWaitMs, timeoutMs)
            let online = await withTimeoutOrNil(ms: waitMs) { await network.awaitOnline(); return true } ?? false
            if !online { throw DIError(step: .NETWORK, message: "No internet connection") }
        }
        guard let result = await awaitValue(startPrepare(), timeoutMs: timeoutMs) else {
            throw DIError(step: .NETWORK, message: "Device setup did not finish in time")
        }
        if case .failure(let error) = result { throw error }
    }

    // MARK: - getDI

    /// On-demand DI check, intelligence first (Android 2.1.0): waits at most `getDIInitWaitMs` for the intelligence
    /// init and fetches whatever its outcome (limited to `getDiMs`), then device setup, config and the signed device
    /// check, which gets the intelligence result or its failure. The server's answer is returned; if the server can't
    /// be reached, the intelligence result built on the device (see `offlineDIResult`). Never kills the app.
    @available(iOS 15.0, *)
    func getDI(_ request: DIRequest) async throws -> DIResponse {
        guard locked({ started }), !OTPlessIntelligence.shared.merchantAppId.isEmpty else {
            throw DIError(step: .NOT_INITIALIZED, message: "Call OTPlessIntelligence.initialize() first")
        }
        let deadline = Date().addingTimeInterval(TimeInterval(Self.getDIDeadlineMs) / 1000)
        func remainingMs() -> Int64 { max(0, Int64(deadline.timeIntervalSinceNow * 1000)) }
        // Intelligence is fetched whatever the init's outcome (done, failed, or still running after the wait).
        if !(await ensureIntelligence(timeoutMs: Self.getDIInitWaitMs)) {
            OTPlessLogger.log("getDI: intelligence init still running, fetching anyway")
        }
        let knownConfig = diConfigUseCase.knownConfig
        let budgetMs = knownConfig?.getDiTimeoutMs ?? DiConfig().getDiTimeoutMs
        var intelligence: SDKCallbackResult
        let initStartedBeforeSetup = hasIntelligenceInitStarted
        if initStartedBeforeSetup {
            intelligence = await fetchIntelligence(updateInfo: request.updateInfo, timeoutMs: budgetMs)
        } else {
            // No credential yet (first launch before bootstrap): the engine can't be asked before its init.
            intelligence = SDKCallbackResult(
                response: nil,
                error: IntelligenceError(requestId: "", errorMessage: "Intelligence init has not started"),
                timedOut: false
            )
        }
        // Waits for device setup (or starts it again if the last run failed).
        do {
            try await awaitPrepared(timeoutMs: remainingMs())
        } catch {
            return try offlineDIResult(error, intelligence, budgetMs: budgetMs, configVersion: knownConfig?.version ?? 0)
        }
        // First launch: setup has just started (and waited for) the intelligence init, so the engine can answer now.
        if !initStartedBeforeSetup, hasIntelligenceInitStarted {
            intelligence = await fetchIntelligence(updateInfo: request.updateInfo, timeoutMs: min(budgetMs, remainingMs()))
        }
        let config = await diConfigUseCase.getDiConfig()
        // getDI starts monitoring again if the host stopped it and the backend has it on. Not awaited: getDI must not
        // wait for the main thread.
        locked { monitoringStopped = false }
        if config.monitoringEnabled { Task { @MainActor in self.applyFreshConfig(config) } }

        let checkData = deviceCheckData(intelligence, budgetMs: budgetMs)
        let useCase = getDIUseCase
        // The rest of the deadline; when it runs out the check is cancelled (with its request) and counts as unreachable.
        let outcome = await withTimeoutOrNil(ms: remainingMs()) { () -> Result<DIResponse, Error> in
            do {
                return .success(try await useCase.deviceCheck(intelligenceData: checkData, config: config, request: request))
            } catch {
                return .failure(error)
            }
        } ?? .failure(DIError(step: .NETWORK, message: "Device check did not finish in time"))
        switch outcome {
        case .success(let response):
            return response
        case .failure(let error):
            return try offlineDIResult(error, intelligence, budgetMs: budgetMs, configVersion: config.version)
        }
    }

    /// Body `data` for getDI's device check: the raw intelligence result, or its failure (with the `requestId` when
    /// intelligence issued one, so the server can fetch the result itself).
    @available(iOS 15.0, *)
    private func deviceCheckData(_ result: SDKCallbackResult, budgetMs: Int64) -> [String: Any] {
        if let response = result.response { return rawJSONWithSession(response) }
        var data: [String: Any] = ["status": "failure", "message": Self.fetchFailureMessage(result, timeoutMs: budgetMs)]
        if let requestId = result.error?.requestId, !requestId.isEmpty { data["requestId"] = requestId }
        return data
    }

    /// getDI's setup or device check failed with `error`. When the server couldn't be reached (no internet, a timeout,
    /// or device setup not finished in time), the host app gets the intelligence result in the server's response
    /// shape, with an empty `dfrId`; without an intelligence result it fails with INTELLIGENCE_FETCH. Any answer from
    /// the server (an HTTP error, a bootstrap rejection) is thrown as it is.
    @available(iOS 15.0, *)
    private func offlineDIResult(_ error: Error, _ intelligence: SDKCallbackResult, budgetMs: Int64, configVersion: Int) throws -> DIResponse {
        if error is CancellationError || !Self.isServerUnreachable(error) { throw error }
        OTPlessLogger.log("getDI: server couldn't be reached (\(error.localizedDescription)), returning the intelligence result")
        guard let response = intelligence.response else {
            throw DIError(
                step: .INTELLIGENCE_FETCH,
                message: "Intelligence returned no result: \(Self.fetchFailureMessage(intelligence, timeoutMs: budgetMs))",
                underlying: intelligence.error.map(Self.nsError)
            )
        }
        return Self.localDIResponse(from: response, configVersion: configVersion)
    }

    /// The intelligence SDK's error (not a Swift `Error`) as an NSError, for `DIError.underlying`.
    private static func nsError(_ error: IntelligenceError) -> NSError {
        NSError(domain: "IdentityFraud.IntelligenceError", code: 0, userInfo: [
            NSLocalizedDescriptionKey: error.errorMessage, "requestId": error.requestId
        ])
    }

    /// True when `error` means the server was not reached at all, rather than an answer from it.
    static func isServerUnreachable(_ error: Error) -> Bool {
        let diError = error as? DIError
        if diError?.httpCode != nil { return false }
        let urlErrors = NetworkMonitor.chain(error).compactMap { $0 as? URLError }
        // A TLS or pinning failure (a pin mismatch cancels the challenge, so it arrives as `cancelled`) means
        // something answered but couldn't be trusted, maybe an interception: that's an error for the host app, never
        // the offline result.
        if urlErrors.contains(where: { Self.trustFailures.contains($0.code) }) { return false }
        // NETWORK: no internet, or device setup didn't finish in time. URLError: no connection, timeouts.
        return diError?.step == .NETWORK || !urlErrors.isEmpty
    }

    private static let trustFailures: Set<URLError.Code> = [
        .cancelled, .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
        .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected,
        .clientCertificateRequired
    ]

    // MARK: - Monitoring

    @MainActor
    private func monitor() -> ProtectMonitor {
        if let existing = protectMonitorStorage { return existing }
        let created = ProtectMonitor(
            // Monitoring starts once setup has the config; this only refreshes config once it is past its exp.
            // No config while the host has monitoring stopped, so nothing runs.
            loadConfig: { [weak self] in
                guard let self = self, !self.isMonitoringStopped else { return nil }
                return await self.diConfigUseCase.getDiConfig()
            },
            check: { [weak self] trigger, config in
                guard #available(iOS 15.0, *) else { return }
                await self?.runProtectCheck(trigger, config)
            }
        )
        protectMonitorStorage = created
        return created
    }

    /// Stops monitoring checks until the next `getDI`. A waiting heartbeat is woken so it stops at once.
    func stopMonitoring() {
        locked { monitoringStopped = true }
        Task { @MainActor in self.monitor().onConfigChanged() }
    }

    /// A config fetched from the server: starts monitoring if it turned it on, else running work follows it.
    @MainActor
    private func applyFreshConfig(_ config: DiConfig) {
        let monitor = self.monitor()
        if config.monitoringEnabled && monitor.start() { return }
        monitor.onConfigChanged()
    }

    /// One monitoring check for `trigger`, under the `config` the monitor decided on: fetches intelligence and
    /// always sends the device check with `trigger`; the server decides. On KILL (possible only while Protect is on)
    /// the app is terminated; on NONE the host app gets the result through the monitor callback.
    @available(iOS 15.0, *)
    private func runProtectCheck(_ trigger: MonitoringTrigger, _ config: DiConfig) async {
        guard await ensureIntelligence() else {
            IntelligenceEvents.protectSkipped(reason: "intelligence_init_failed", trigger: trigger.rawValue)
            return
        }
        let network = NetworkMonitor.shared
        let fetched = await fetchIntelligence(updateInfo: nil, timeoutMs: Self.intelligenceFetchTimeoutMs)
        guard let intelligence = fetched.response else {
            // Offline, intelligence is expected to give nothing: the host is told the check couldn't run.
            if !network.isOnline { return reportOfflineCheck(trigger, cause: fetched.error.map(Self.nsError)) }
            IntelligenceEvents.protectSkipped(reason: "intelligence_fetch_failed", trigger: trigger.rawValue)
            return
        }
        let data = rawJSONWithSession(intelligence)
        let requestId = intelligence.requestId ?? ""
        // Don't call the server if the app went to the background meanwhile.
        if Task.isCancelled { return }
        // The host stopped monitoring while intelligence was fetched: no device check (and so no KILL) after that.
        if isMonitoringStopped { return }
        // The device check needs internet and the complete setup. Without internet the host app is told through the
        // monitor callback instead; a setup that failed on its own is not retried here.
        guard network.isOnline,
              let setup = await awaitValue(startPrepare(restartFailed: false), timeoutMs: Self.prepareWaitMs) else {
            return reportOfflineCheck(trigger)
        }
        if case .failure(let error) = setup {
            if network.isNoInternet(error) { return reportOfflineCheck(trigger, cause: error) }
            IntelligenceEvents.protectSkipped(reason: "setup_failed", trigger: trigger.rawValue)
            return
        }
        IntelligenceEvents.protectDeviceCheck(trigger: trigger.rawValue, requestId: requestId)
        do {
            let result = try await getDIUseCase.deviceCheck(
                intelligenceData: data, config: config, request: DIRequest(), trigger: trigger.rawValue
            )
            IntelligenceEvents.protectResult(trigger: trigger.rawValue, success: true, sdkAction: result.sdkAction)
            // The host may have stopped monitoring, or the app gone to the background, while the check was in
            // flight: then the answer is not acted on (above all, no KILL after stopMonitoring()).
            if Task.isCancelled || isMonitoringStopped { return }
            switch result.sdkAction {
            case DIResponse.sdkActionKill: terminateApp()
            case DIResponse.sdkActionNone: notifyMonitor(.success(result))
            default: break
            }
        } catch is CancellationError {
            return // cancelled, not failed: no result event
        } catch {
            if Task.isCancelled { return }
            if network.isNoInternet(error) { return reportOfflineCheck(trigger, cause: error) }
            let diError = error as? DIError
            IntelligenceEvents.protectResult(
                trigger: trigger.rawValue, success: false, httpCode: diError?.httpCode, errorCode: diError?.errorCode
            )
        }
    }

    /// The check can't reach the server: no KILL (that is the server's decision); the host app gets a `NETWORK`
    /// failure through the monitor callback. Monitoring carries on.
    private func reportOfflineCheck(_ trigger: MonitoringTrigger, cause: Error? = nil) {
        OTPlessLogger.log("monitor: \(trigger.rawValue) check couldn't reach the server, reporting through the callback")
        IntelligenceEvents.protectResult(trigger: trigger.rawValue, success: false, sdkAction: Self.sdkActionOfflineMonitor)
        notifyMonitor(.failure(DIError(step: .NETWORK, message: "No internet connection", underlying: cause)))
    }

    /// Monitoring can't produce results anymore in this process; the host app gets `error` through the callback.
    private func reportMonitoringTerminated(_ error: DIError) {
        OTPlessLogger.log("monitor: terminated, \(error.step.rawValue): \(error.message)")
        notifyMonitor(.failure(error))
    }

    private func notifyMonitor(_ result: Result<DIResponse, DIError>) {
        locked { monitorCallback }?(result)
    }

    /// Ends the app after the server returned `sdkAction: KILL`. The host app is not told: kills are reported by
    /// server webhook, never through an in-app callback.
    private func terminateApp() -> Never {
        NSLog("[OTPless] Protect: device check returned KILL, terminating.")
        exit(0)
    }

    /// The response built on the device from the intelligence result, for getDI when the server couldn't be reached:
    /// the shape the server sends, without a `dfrId`, scores or signal codes, and `recommendedAction = CHECK_NETWORK`
    /// (the decision needs the server). Missing values are left out, as the server does.
    static func localDIResponse(from response: IntelligenceResponse, configVersion: Int) -> DIResponse {
        let extra = response.additionalData ?? [:]
        func nonEmpty(_ key: String) -> String? { extra[key].flatMap { $0.isEmpty ? nil : $0 } }
        var flags: [String: Any] = [:]
        flags["isJailBroken"] = response.jailbroken?.boolValue
        flags["isEmulator"] = response.simulator?.boolValue
        flags["isHooking"] = response.hooking?.boolValue
        flags["isCloned"] = response.cloned?.boolValue
        flags["isAppTampered"] = response.appTampering?.boolValue
        flags["isVpn"] = response.vpn?.boolValue
        flags["isProxy"] = response.proxy?.boolValue
        flags["isGeoSpoofed"] = response.geoSpoofed?.boolValue
        flags["isMirroredScreen"] = response.mirroredScreen?.boolValue
        // additionalData sends these as "true"/"false" strings.
        flags["accessibilityEnabled"] = extra["accessibilityEnabled"].flatMap(Bool.init)
        flags["onCall"] = extra["onCall"].flatMap(Bool.init)
        var riskAssessment: [String: Any] = ["flags": flags]
        riskAssessment["sessionRiskLevel"] = nonEmpty("riskLevel")
        riskAssessment["deviceRiskLevel"] = nonEmpty("deviceRiskLevel")
        var deviceContext: [String: Any] = ["os": "IOS"]
        deviceContext["brand"] = response.deviceMeta?.brand
        deviceContext["model"] = response.deviceMeta?.model
        deviceContext["osVersion"] = response.deviceMeta?.iOSVersion
        var networkContext: [String: Any] = [:]
        networkContext["ipAddress"] = response.ip
        networkContext["isp"] = response.ipDetails?.isp
        var signals: [String: Any] = [
            "status": "SUCCESS",
            "riskAssessment": riskAssessment,
            "deviceContext": deviceContext,
            "networkContext": networkContext
        ]
        signals["deviceId"] = response.deviceId
        // Same nesting as the server's answer, so host apps read both the same way.
        return DIResponse(data: [
            "dfrId": "",
            "sdkAction": DIResponse.sdkActionNone,
            "configVersion": configVersion,
            "diResult": ["signals": signals, "recommendedAction": "CHECK_NETWORK"]
        ])
    }

    // MARK: - Intelligence state

    /// Applies `state` to the intelligence SDK. Calls made before the intelligence init started are kept and applied
    /// once it has (Android `updateIntelligenceState`).
    func updateIntelligenceState(_ state: IntelligenceState) {
        let pending = PendingState(state)
        let queued: Bool = locked {
            if initTask != nil { return false }
            pendingStates.append(pending)
            return true
        }
        if !queued { apply([pending]) }
    }

    /// Applies the states queued before the init started, in order.
    private func flushPendingStates() {
        let states: [PendingState] = locked {
            defer { pendingStates.removeAll() }
            return pendingStates
        }
        if !states.isEmpty { apply(states) }
    }

    /// On the main thread (screen protection changes the view controller's window). A screen protection for a view
    /// controller that is gone meanwhile is skipped.
    private func apply(_ states: [PendingState]) {
        guard #available(iOS 15.0, *) else { return }
        Task { @MainActor in
            for state in states {
                switch state {
                case .info(let updateInfo):
                    self.applyUpdateOptions(updateInfo)
                #if canImport(UIKit)
                case .screenProtection(let startCapture, let box):
                    guard let viewController = box.value else { continue }
                    if startCapture {
                        IdentitySDK.getInstance().protectScreenCapture(viewController)
                    } else {
                        IdentitySDK.getInstance().stopScreenCaptureProtection(viewController)
                    }
                #endif
                }
            }
        }
    }

    // MARK: - Intelligence fetch

    /// Intelligence fetch with retries, limited as a whole to `timeoutMs`.
    @available(iOS 15.0, *)
    private func fetchIntelligence(updateInfo: UpdateInfo?, timeoutMs: Int64) async -> SDKCallbackResult {
        let result = await withTimeoutOrNil(ms: timeoutMs) { await self.fetchIntelligenceWithRetry(updateInfo) }
            ?? SDKCallbackResult(response: nil, error: nil, timedOut: true)
        // Every intelligence fetch reports its result, as on Android (getDI, monitoring and v1 alike).
        IntelligenceEvents.requestIntelligenceResult(success: result.response != nil)
        return result
    }

    // 500ms-base exponential retry (4 max), as on Android. Options are applied with the first fetch only.
    @available(iOS 15.0, *)
    private func fetchIntelligenceWithRetry(_ updateInfo: UpdateInfo?) async -> SDKCallbackResult {
        var backoff = BackoffTimer(baseDelayMs: 500, maxAttempts: 4)
        var options = updateInfo
        while true {
            let result = await fetchOnce(applying: options)
            options = nil
            if result.response != nil || Task.isCancelled { return result }
            guard let delayMs = backoff.nextDelayMs() else { return result }
            IntelligenceEvents.fetchIntelligenceRetry(delayMs: delayMs)
            OTPlessLogger.log("Engine retry in \(delayMs)ms…")
            do {
                try await Task.sleep(nanoseconds: delayMs * 1_000_000)
            } catch {
                return result
            }
        }
    }

    /// Applies `updateInfo` (if any) and fetches under one lock, so a concurrent fetch (getDI, a monitoring check,
    /// fetchIntelligence) can't pick up another caller's options. A cancelled wait releases the lock at once.
    @available(iOS 15.0, *)
    private func fetchOnce(applying updateInfo: UpdateInfo?) async -> SDKCallbackResult {
        flushPendingStates()
        return await fetchLock.withLock {
            if let updateInfo = updateInfo { applyUpdateOptions(updateInfo) }
            return await OnceContinuation<SDKCallbackResult>().wait(
                cancelledValue: SDKCallbackResult(response: nil, error: nil, timedOut: true)
            ) { once in
                IdentitySDK.getInstance().getIntelligence(listener: BridgeListener { response, error in
                    once.resume(SDKCallbackResult(response: response, error: error))
                })
            }
        }
    }

    @available(iOS 15.0, *)
    private func rawJSONWithSession(_ response: IntelligenceResponse) -> [String: Any] {
        var data = buildRawJSON(from: response)
        data["sessionId"] = IdentitySDK.getInstance().getSessionId()
        return data
    }

    // MARK: - Get Score (v1 intelligence push)

    internal func getScore(
        params: [String: String]? = nil,
        updateInfo: UpdateInfo? = nil,
        completion: @escaping @Sendable (_ response: IntelligenceResponse?, _ error: IntelligenceError?, _ apiResponse: IntelligenceApiResponse?) -> Void
    ) {

        guard #available(iOS 15.0, *) else {
            IntelligenceEvents.getScoreFailed(reason: "ios_version_unsupported")
            let error = IntelligenceError(
                requestId: OtplessEventIO.shared.trackingIds.sessionId,
                errorMessage: "Unsupported iOS version"
            )
            completion(nil, error, nil)
            return
        }

        IntelligenceEvents.requestIntelligenceStart()
        OTPlessLogger.log("Fetching device intelligence — tsId: \(OtplessEventIO.shared.trackingIds.sessionId)")

        Task {
            // Needs only the intelligence init; on a first launch that waits for setup to provide the credential.
            var initialized = await self.ensureIntelligence()
            if !initialized && !self.hasIntelligenceInitStarted {
                IntelligenceEvents.awaitingInit()
                _ = await awaitValue(self.startPrepare(), timeoutMs: Self.prepareWaitMs)
                initialized = await self.ensureIntelligence()
            }
            guard initialized else {
                IntelligenceEvents.requestIntelligenceInitFailed()
                completion(nil, IntelligenceError(
                    requestId: OtplessEventIO.shared.trackingIds.sessionId,
                    errorMessage: "SDK initialization failed"
                ), nil)
                return
            }

            let result = await self.fetchIntelligence(updateInfo: updateInfo, timeoutMs: Self.intelligenceFetchTimeoutMs)
            // Like Android, the server always gets the push, success or failure, and the host gets the push's answer:
            // a failed fetch can still return a dfrId.
            var body = self.intelligencePushBody(result)
            self.appendPushFields(to: &body, params: params)
            let pushResult = await self.sendIntelligenceDataWithRetry(data: body)
            let publicResponse = pushResult.flatMap { push -> IntelligenceApiResponse? in
                guard let dfrId = push.dfrId, !dfrId.isEmpty else { return nil }
                return IntelligenceApiResponse(
                    dfrId: dfrId,
                    intelligenceResponse: push.rawResponse["intelligenceResponse"] as? [String: Any]
                )
            }
            if let publicResponse = publicResponse {
                completion(result.response, nil, publicResponse)
            } else if let sdkError = result.error {
                completion(nil, sdkError, nil)
            } else if result.response == nil {
                completion(nil, IntelligenceError(
                    requestId: OtplessEventIO.shared.trackingIds.sessionId,
                    errorMessage: Self.fetchFailureMessage(result, timeoutMs: Self.intelligenceFetchTimeoutMs)
                ), nil)
            } else {
                completion(result.response, nil, nil)
            }
        }
    }

    /// Android `getDeviceIntelligenceAsJSON`: success sends `{data: <intelligence + sessionId>, status: "success"}`;
    /// failure sends `{status: "failure", message, requestId}`, where only an intelligence error has a requestId.
    @available(iOS 15.0, *)
    private func intelligencePushBody(_ result: SDKCallbackResult) -> [String: Any] {
        if let response = result.response {
            OTPlessLogger.log("IdentityFraud response received — requestId: \(response.requestId ?? "nil")")
            let data = rawJSONWithSession(response)
            IntelligenceEvents.fetchPlayIntelligenceResult(payload: data)
            return ["data": data, "status": "success"]
        }
        var body: [String: Any] = ["status": "failure"]
        if let sdkError = result.error {
            OTPlessLogger.log("IdentityFraud error — requestId: \(sdkError.requestId), message: \(sdkError.errorMessage)", level: .error)
            IntelligenceEvents.fetchPlayIntelligenceError(requestId: sdkError.requestId, message: sdkError.errorMessage)
            body["requestId"] = sdkError.requestId
        }
        body["message"] = Self.fetchFailureMessage(result, timeoutMs: Self.intelligenceFetchTimeoutMs)
        return body
    }

    private static func fetchFailureMessage(_ result: SDKCallbackResult, timeoutMs: Int64) -> String {
        if let sdkError = result.error { return sdkError.errorMessage }
        return result.timedOut ? "Intelligence did not answer within \(timeoutMs)ms" : "Something went wrong!!"
    }

    /// Map our public `UpdateInfo` onto IdentityFraud's `UpdateOption` builder using its typed setters.
    ///
    /// `setUserId(_:)`, `setPhoneNumber(_:)`, and `setMerchantId(_:)` take `String?` in IdentityFraud's
    /// swiftinterface and are gated behind the `$NonescapableTypes` Swift feature, so they are not called here.
    @available(iOS 15.0, *)
    private func applyUpdateOptions(_ updateInfo: UpdateInfo) {
        let builder = UpdateOption.UpdateOptionBuilder()
        if let phoneInput = updateInfo.phoneInputType {
            builder.setPhoneInputType(phoneInput.identityFraudValue)
        }
        if let otpInput = updateInfo.otpInputType {
            builder.setOtpInputType(otpInput.identityFraudValue)
        }
        if let userEvent = updateInfo.userEventType {
            builder.setUserEventType(userEvent.identityFraudValue)
        }
        if let attrs = updateInfo.additionalInput, !attrs.isEmpty {
            _ = builder.setAdditionalAttributes(attrs)
        }
        IdentitySDK.getInstance().updateOptions(updateOption: builder.build())
    }

    // MARK: - Request Body Builder

    /// Adds what Android adds around the intelligence part, in the same order: the cached `state`, the host's params
    /// (reserved keys skipped), `inId` / `tsId`, and `deviceIds`. iOS also keeps `platform` and `appId`.
    private func appendPushFields(to body: inout [String: Any], params: [String: String]?) {
        let state = SecureStore.read(SecureStore.Keys.state)
        if !state.isEmpty { body["state"] = state }
        for (key, value) in params ?? [:] where !Self.reservedParamKeys.contains(key) {
            body[key] = value
        }
        body["inId"] = OtplessEventIO.shared.trackingIds.installationId
        body["tsId"] = OtplessEventIO.shared.trackingIds.sessionId
        body["deviceIds"] = DeviceIdProviderFactory.shared.getIds()
        body["platform"] = "IOS"
        body["appId"] = OTPlessIntelligence.shared.merchantAppId
    }

    /// Keys the host's params can't set (Android's reserved set); the SDK-set fields after them win anyway.
    private static let reservedParamKeys: Set<String> = ["data", "status", "requestId", "message"]

    // MARK: - Push to Backend

    private func buildRawJSON(from response: IntelligenceResponse) -> [String: Any] {
        guard
            let data = try? JSONEncoder().encode(response),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return ["message": "Failed to encode IntelligenceResponse"]
        }
        return dict
    }

    // Retry schedule: BackoffTimer (500ms base, exponential, 4 max attempts). Matches Android.
    @discardableResult
    private func sendIntelligenceDataWithRetry(data: [String: Any]) async -> IntelligencePushResult? {
        var backoff = BackoffTimer(baseDelayMs: 500, maxAttempts: 4)

        while true {
            guard !Task.isCancelled else { return nil }

            IntelligenceEvents.pushIntelligenceStart()
            let attemptNum = backoff.attemptsMade + 1
            OTPlessLogger.log("Intelligence push attempt \(attemptNum)")
            let response = await intelligenceDataUseCase.invoke(bodyParams: data)

            switch response {
            case .success(let resp):
                // Any 2xx is a success, as on Android, with or without a dfrId.
                let dfrId = resp?.dfrId ?? ""
                OTPlessLogger.log("Intelligence push succeeded — dfrId: \(dfrId.isEmpty ? "none" : dfrId)")
                IntelligenceEvents.pushIntelligenceSuccess(response: IntelligenceApiResponse(
                    dfrId: dfrId,
                    intelligenceResponse: resp?.rawResponse["intelligenceResponse"] as? [String: Any]
                ))
                return resp

            case .error(let error):
                OTPlessLogger.log("Intelligence push failed (attempt \(attemptNum)) — \(error.message)", level: .error)
                guard let delayMs = backoff.nextDelayMs() else {
                    IntelligenceEvents.pushIntelligenceFailed(statusCode: error.statusCode == 0 ? nil : error.statusCode)
                    return nil
                }
                IntelligenceEvents.pushIntelligenceRetry(
                    delayMs: delayMs,
                    statusCode: error.statusCode == 0 ? nil : error.statusCode
                )
                try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            }
        }
    }

    private static func currentTimeMs() -> Int {
        Int(Date().timeIntervalSince1970 * 1000)
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }
}

// MARK: - SDKCallbackResult
// @unchecked Sendable wrapper so IntelligenceResponse / IntelligenceError (NSObject subclasses from an
// @_implementationOnly import) can be passed through continuations, which require Sendable.
private struct SDKCallbackResult: @unchecked Sendable {
    let response: IntelligenceResponse?
    let error: IntelligenceError?
    var timedOut = false
}

// MARK: - BridgeListener
private final class BridgeListener: NSObject, IntelligenceResponseListener {

    private let handler: @Sendable (IntelligenceResponse?, IntelligenceError?) -> Void

    init(handler: @escaping @Sendable (IntelligenceResponse?, IntelligenceError?) -> Void) {
        self.handler = handler
    }

    func onSuccess(response: IntelligenceResponse) {
        handler(response, nil)
    }

    func onError(error: IntelligenceError) {
        handler(nil, error)
    }
}

#if canImport(UIKit)
import UIKit
#endif

/// An `IntelligenceState` waiting to be applied; holds a screen-protection view controller weakly, so a queued call
/// doesn't keep a closed screen alive.
private enum PendingState {
    case info(UpdateInfo)
    #if canImport(UIKit)
    case screenProtection(startCapture: Bool, WeakViewController)
    #endif

    init(_ state: IntelligenceState) {
        switch state {
        case .info(let updateInfo): self = .info(updateInfo)
        #if canImport(UIKit)
        case .screenProtection(let startCapture, let viewController):
            self = .screenProtection(startCapture: startCapture, WeakViewController(viewController))
        #endif
        }
    }
}

#if canImport(UIKit)
private final class WeakViewController: @unchecked Sendable {
    weak var value: UIViewController?
    init(_ value: UIViewController) { self.value = value }
}
#endif
