import Foundation
import OtplessEventIO

/// Device setup (device key, bootstrap, config) and the DI config cache. Port of Android's DiConfigUseCase.
internal final class DiConfigUseCase: @unchecked Sendable {

    private static let networkRetryStartMs: UInt64 = 2_000
    private static let networkRetryMaxMs: UInt64 = 60_000
    /// Registration errors a fresh key can't fix, so they are not retried.
    private static let permanentKeyErrors: Set<DeviceKeyError.Code> = [.UNSUPPORTED, .INVALID_CONFIG, .INVALID_APP_ID]

    private let repository: DiRepositoryProtocol
    private let network: NetworkMonitor
    private let stateLock = NSLock()
    private let bootstrapLock = AsyncLock()
    private let configLock = AsyncLock()
    private let setupLock = AsyncLock()

    private var bootstrap: BootstrapData?
    private var diConfig: DiConfig?
    // diConfig was fetched from the server in this process (not loaded from disk).
    private var freshConfig = false
    private var setupConfig: DiConfig?
    private var refreshingWhenOnline = false
    private var savedConfigLoaded = false
    private var savedConfigValue: DiConfig?

    /// Called with every config fetched from the server, so running monitoring can follow it.
    var onConfigUpdated: (@Sendable (DiConfig) -> Void)?

    init(repository: DiRepositoryProtocol = DiRepository.shared, network: NetworkMonitor = .shared) {
        self.repository = repository
        self.network = network
    }

    /// The bootstrap fetched by an earlier call, or nil; never calls the network.
    var cachedBootstrap: BootstrapData? { locked { bootstrap } }

    /// Config saved by an earlier launch, so monitoring and getDI have one at once, offline too; nil on first run.
    var savedConfig: DiConfig? {
        locked {
            if !savedConfigLoaded {
                savedConfigLoaded = true
                let json = SecureStore.read(SecureStore.Keys.diConfig)
                savedConfigValue = json.isEmpty ? nil : try? JSONDecoder().decode(DiConfig.self, from: Data(json.utf8))
            }
            return savedConfigValue
        }
    }

    /// The config fetched in this process, else the saved one; never calls the network.
    var knownConfig: DiConfig? { locked { diConfig } ?? savedConfig }

    // MARK: - Device setup

    /// Device setup, the gate for every signed call: registers the device key, then fetches bootstrap and config.
    /// Once per process: after it succeeds, later calls return the same config at once; one run at a time. Without
    /// internet it does not fail: it waits for the network and tries again, for as long as it takes. It fails only
    /// on a device error (e.g. Keychain) or an error response from the server.
    func prepare() async throws -> DiConfig {
        try await setupLock.withLock {
            if let config = locked({ setupConfig }) { return config }
            let config = try await runSetupUntilOnline()
            locked { setupConfig = config }
            return config
        }
    }

    private func runSetupUntilOnline() async throws -> DiConfig {
        var waitMs = Self.networkRetryStartMs
        while true {
            do {
                try await registerDeviceKey()
                let bootstrapData = try await getBootstrap()
                return try await loadDiConfig(fallbackVersion: bootstrapData.configVersion)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard isNetworkDependent(error) else { throw error }
                OTPlessLogger.log("device setup waiting for the network: \(error.localizedDescription)")
                await network.awaitOnline()
                // A network can be up before DNS and routes are, so give it a moment, and back off if it keeps failing.
                try await Task.sleep(nanoseconds: waitMs * 1_000_000)
                waitMs = min(waitMs * 2, Self.networkRetryMaxMs)
                // SSL pinning doesn't watch the network itself; a manifest load that failed offline is retried here.
                _ = await repository.retrySslPinning()
            }
        }
    }

    /// Failures that are waited out (with backoff) rather than treated as final, and that never cost the device key:
    /// - no internet;
    /// - a timeout on a slow network (online, but the server didn't answer in time);
    /// - SSL pinning not ready yet: on a fresh install that starts offline the pin manifest can't load, and it loads
    ///   again once the network is back;
    /// - a locked Keychain (a background launch before the first unlock), which clears once the device is unlocked.
    private func isNetworkDependent(_ error: Error) -> Bool {
        network.isNoInternet(error) || NetworkMonitor.chain(error).contains {
            if ($0 as? URLError)?.code == .timedOut { return true }
            let code = ($0 as? DeviceKeyError)?.code
            return code == .PINNING_NOT_READY || code == .STORAGE_UNAVAILABLE
        }
    }

    /// Registers the device key. If that fails with an error a fresh key may fix (not a permanent one, and not a
    /// missing network), drops the key and registers once more. Throws `DIError` (ATTESTATION) if it still fails.
    private func registerDeviceKey() async throws {
        var lastError: Error
        do {
            try await DeviceKeyManager.register()
            return
        } catch {
            lastError = error
        }
        IntelligenceEvents.deviceKeyRegister(attempt: 1, error: lastError)
        let noInternet = isNetworkDependent(lastError)
        let code = (lastError as? DeviceKeyError)?.code
        if !noInternet && !(code.map(Self.permanentKeyErrors.contains) ?? false) {
            OTPlessLogger.log("device key: invalidating and registering again with a fresh key")
            DeviceKeyManager.service().invalidate()
            do {
                try await DeviceKeyManager.register()
                IntelligenceEvents.deviceKeyRegister(attempt: 2, error: nil)
                return
            } catch {
                lastError = error
                IntelligenceEvents.deviceKeyRegister(attempt: 2, error: error)
            }
        }
        throw DIError(
            step: .ATTESTATION, message: "Device attestation failed: \(lastError.localizedDescription)",
            errorCode: (lastError as? DeviceKeyError)?.serverErrorCode, underlying: lastError
        )
    }

    /// Config for `prepare`: a fresh one from the server (unless one fetched in this process is still valid). A
    /// missing network fails, so `prepare` waits and retries; any other failure serves the cache or the defaults.
    private func loadDiConfig(fallbackVersion: Int) async throws -> DiConfig {
        try await configLock.withLock {
            if let config = freshValidConfig() { return config }
            do {
                let response = try await withDiRetry { try await repository.diConfig() }
                return onFreshConfig(response.toDiConfig(fallbackVersion: fallbackVersion))
            } catch {
                if network.isNoInternet(error) { throw error }
                OTPlessLogger.log("di config fetch failed: \(error.localizedDescription)", level: .error)
                return cachedOrDefault(fallbackVersion: fallbackVersion)
            }
        }
    }

    // MARK: - Bootstrap

    /// Signed `POST /di/bootstrap`, fetched once per process: the intelligence credential and the config version.
    func getBootstrap() async throws -> BootstrapData {
        try await bootstrapLock.withLock {
            if let existing = locked({ bootstrap }) { return existing }
            let fetched = try await fetchBootstrap()
            locked { bootstrap = fetched }
            return fetched
        }
    }

    private func fetchBootstrap() async throws -> BootstrapData {
        let body = DiRequestBody.bootstrap(
            packageName: Bundle.main.bundleIdentifier ?? "",
            installId: OtplessEventIO.shared.trackingIds.installationId
        )
        let response = try await withDiRetry { try await repository.diBootstrap(body: body) }
        let result = BootstrapData(
            intelligenceClientId: response.intelligenceClientId ?? "",
            secret: response.secret ?? "",
            configVersion: response.configVersion ?? 0
        )
        if result.intelligenceClientId.isEmpty || result.secret.isEmpty {
            throw DIError(step: .BOOTSTRAP, message: "Bootstrap returned no credential")
        }
        // Lets later launches init intelligence at startup with the same credential.
        SecureStore.saveCredential(clientId: result.intelligenceClientId, secret: result.secret)
        OTPlessLogger.log("bootstrap ok: \(result)")
        return result
    }

    // MARK: - Config

    func getDiConfig() async -> DiConfig {
        await getDiConfig(fallbackVersion: cachedBootstrap?.configVersion ?? 0)
    }

    /// Signed `GET /di/config`. A config fetched from the server in this process is served until its `exp`.
    /// Otherwise the server is asked first; if that fails, the cached config (memory, else saved by an earlier launch)
    /// or the server defaults are served. Offline the server isn't asked: the cache is served and a background job
    /// fetches as soon as the network is back. Every fresh config goes to `onConfigUpdated`.
    func getDiConfig(fallbackVersion: Int) async -> DiConfig {
        if let config = freshValidConfig() { return config }
        return await configLock.withLock {
            // Another caller may have fetched it while this one waited for the lock.
            if let config = freshValidConfig() { return config }
            if let fetched = await fetchFreshOrNil(fallbackVersion: fallbackVersion) { return fetched }
            return cachedOrDefault(fallbackVersion: fallbackVersion)
        }
    }

    private func freshValidConfig() -> DiConfig? {
        locked { (freshConfig && !(diConfig?.isExpired() ?? true)) ? diConfig : nil }
    }

    private func cachedOrDefault(fallbackVersion: Int) -> DiConfig {
        if let config = locked({ diConfig }) ?? savedConfig { return config }
        var config = DiConfig()
        config.version = fallbackVersion
        return config
    }

    /// Fetches from the server; nil on failure. Offline it doesn't try, and fetches in the background instead.
    /// Call with `configLock` held.
    private func fetchFreshOrNil(fallbackVersion: Int) async -> DiConfig? {
        guard network.isOnline else {
            refreshWhenOnline(fallbackVersion: fallbackVersion)
            return nil
        }
        do {
            let response = try await withDiRetry { try await repository.diConfig() }
            return onFreshConfig(response.toDiConfig(fallbackVersion: fallbackVersion))
        } catch {
            OTPlessLogger.log("di config fetch failed: \(error.localizedDescription)", level: .error)
            if network.isNoInternet(error) { refreshWhenOnline(fallbackVersion: fallbackVersion) }
            return nil
        }
    }

    /// One background job at a time: waits for the network, then fetches, until a fresh config arrives or the
    /// server answers with an error (then the next request asks the server again).
    private func refreshWhenOnline(fallbackVersion: Int) {
        let start: Bool = locked {
            if refreshingWhenOnline { return false }
            refreshingWhenOnline = true
            return true
        }
        guard start else { return }
        Task { [weak self] in
            guard let self = self else { return }
            defer { self.locked { self.refreshingWhenOnline = false } }
            var waitMs = Self.networkRetryStartMs
            while !Task.isCancelled {
                await self.network.awaitOnline()
                try? await Task.sleep(nanoseconds: waitMs * 1_000_000)
                let done: Bool = await self.configLock.withLock {
                    if self.freshValidConfig() != nil { return true }
                    do {
                        let response = try await withDiRetry { try await self.repository.diConfig() }
                        _ = self.onFreshConfig(response.toDiConfig(fallbackVersion: fallbackVersion))
                        return true
                    } catch {
                        OTPlessLogger.log("di config background fetch failed: \(error.localizedDescription)", level: .error)
                        return !self.network.isNoInternet(error)
                    }
                }
                if done { return }
                waitMs = min(waitMs * 2, Self.networkRetryMaxMs)
            }
        }
    }

    /// Caches a config fetched from the server, saves it for later launches, and tells `onConfigUpdated`.
    private func onFreshConfig(_ config: DiConfig) -> DiConfig {
        locked {
            diConfig = config
            freshConfig = true
        }
        if let data = try? JSONEncoder().encode(config), let json = String(data: data, encoding: .utf8) {
            SecureStore.save(SecureStore.Keys.diConfig, json)
        }
        OTPlessLogger.log("di config refreshed: version \(config.version)")
        onConfigUpdated?(config)
        return config
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock(); defer { stateLock.unlock() }
        return try body()
    }
}
