import XCTest
import OtplessEventIO
@testable import OTPlessIntelligence
import IdentityFraud

final class DiRetryTests: XCTestCase {

    private func error(httpCode: Int? = nil, underlying: Error? = nil) -> DIError {
        DIError(step: .DEVICE_CHECK, message: "failed", httpCode: httpCode, underlying: underlying)
    }

    func testServerErrorsAreRetried() {
        XCTAssertTrue(error(httpCode: 500).isRetryable)
        XCTAssertTrue(error(httpCode: 503).isRetryable)
    }

    func testClientErrorsAreNotRetried() {
        XCTAssertFalse(error(httpCode: 400).isRetryable)
        XCTAssertFalse(error(httpCode: 401).isRetryable)
    }

    func testNetworkErrorsAreRetriedButTimeoutsAreNot() {
        XCTAssertTrue(error(underlying: URLError(.networkConnectionLost)).isRetryable)
        XCTAssertTrue(error(underlying: URLError(.cannotFindHost)).isRetryable)
        XCTAssertFalse(error(underlying: URLError(.timedOut)).isRetryable)
        XCTAssertFalse(error(underlying: NSError(domain: "signing", code: 1)).isRetryable)
    }

    func testRetriesServerErrorTwiceThenGivesUp() async {
        var calls = 0
        do {
            _ = try await withDiRetry { () async throws -> Int in
                calls += 1
                throw self.error(httpCode: 502)
            }
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(calls, 3)
        }
    }
}

final class DiSigningTests: XCTestCase {

    func testHeadersContainAppIdSignatureAndScheme() {
        let assertion = SignatureHeaders(keyId: "k_1", timestamp: 1, nonce: "n", signature: "YQ==", scheme: SignatureHeaders.schemeAppAttest)
        XCTAssertEqual(DiSigning.headers(appId: "app-1", signature: assertion)["X-OTPL-Scheme"], "IOS_APP_ATTEST")

        let signature = SignatureHeaders(keyId: "k_1", timestamp: 1_763_000_000_000, nonce: "abc", signature: "c2ln")
        XCTAssertEqual(DiSigning.headers(appId: "app-1", signature: signature), [
            "appId": "app-1",
            "X-OTPL-Key-Id": "k_1",
            "X-OTPL-Ts": "1763000000000",
            "X-OTPL-Nonce": "abc",
            "X-OTPL-Sig": "c2ln",
            "X-OTPL-Scheme": "IOS_ECDSA"
        ])
    }

    func testSignedPathsHaveLeadingSlashAndNoQuery() {
        for path in [DiSigning.pathBootstrap, DiSigning.pathConfig, DiSigning.pathDeviceCheck] {
            XCTAssertTrue(path.hasPrefix("/") && !path.contains("?"), path)
        }
    }

    func testDeviceCheckBodyOmitsUnsetFieldsAndEmbedsIntelligenceData() throws {
        var body = DiRequestBody.deviceCheck(
            data: ["requestId": "r1"], trigger: "ON_DEMAND", configVersion: 3, protectEnabled: false,
            request: DIRequest(intent: "LOGIN")
        )
        // Tracking ids, as in the v1 push (Android 2.1.0).
        XCTAssertEqual(body.removeValue(forKey: "inId") as? String, OtplessEventIO.trackingIds.installationId)
        XCTAssertEqual(body.removeValue(forKey: "tsId") as? String, OtplessEventIO.trackingIds.sessionId)
        XCTAssertEqual(
            String(data: try DiRequestBody.encode(body), encoding: .utf8),
            #"{"configVersion":3,"data":{"requestId":"r1"},"intent":"LOGIN","protectEnabled":false,"trigger":"ON_DEMAND"}"#
        )
    }

    func testDeviceCheckReturnsTheWholeServerResponse() async throws {
        // "Response 200, no kill" with a field the SDK doesn't know: it reaches the host app as it is.
        let json = """
        {"dfrId":"drfId_3f2a","sdkAction":"NONE","configVersion":4,"newFlag":true,
         "diResult":{"signals":{"status":"SUCCESS","riskAssessment":{"deviceRiskLevel":"LOW","flags":{"isHooking":true}}},
                     "score":null,"recommendedAction":"ALLOW"}}
        """
        let server = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let response = try await GetDIUseCase(repository: FakeDiRepository(response: server))
            .deviceCheck(intelligenceData: [:], config: DiConfig(), request: DIRequest())
        XCTAssertEqual(response.data["dfrId"] as? String, "drfId_3f2a")
        XCTAssertEqual(response.data["newFlag"] as? Bool, true)
        XCTAssertEqual(response.data["configVersion"] as? Int, 4)
        let signals = (response.data["diResult"] as? [String: Any])?["signals"] as? [String: Any]
        XCTAssertEqual(((signals?["riskAssessment"] as? [String: Any])?["flags"] as? [String: Any])?["isHooking"] as? Bool, true)
        XCTAssertEqual(response.sdkAction, DIResponse.sdkActionNone)
        XCTAssertTrue(NSDictionary(dictionary: response.toDictionary()).isEqual(to: server))
    }

    func testDeviceCheckFillsConfigVersionAndDefaultsSdkActionToNone() async throws {
        var config = DiConfig()
        config.version = 9
        let response = try await GetDIUseCase(repository: FakeDiRepository(response: ["dfrId": "d1", "sdkAction": ""]))
            .deviceCheck(intelligenceData: [:], config: config, request: DIRequest())
        XCTAssertEqual(response.data["configVersion"] as? Int, 9)
        XCTAssertEqual(response.sdkAction, DIResponse.sdkActionNone)
        XCTAssertEqual(DIResponse(data: ["sdkAction": "KILL"]).sdkAction, DIResponse.sdkActionKill)
    }

    @available(iOS 15.0, *)
    func testLocalResponseHasTheServerShapeWithoutNulls() throws {
        let intelligence = IntelligenceResponse(sessionId: "s", deviceId: "dev1", requestId: "r")
        intelligence.jailbroken = NSNumber(value: true)
        intelligence.vpn = NSNumber(value: false)
        intelligence.ip = "1.2.3.4"
        intelligence.additionalData = ["riskLevel": "HIGH", "deviceRiskLevel": "", "onCall": "true"]
        let data = DeviceIntelligenceManager.localDIResponse(from: intelligence, configVersion: 5).data
        XCTAssertEqual(Set(data.keys), ["dfrId", "sdkAction", "configVersion", "diResult"])
        XCTAssertEqual(data["dfrId"] as? String, "")
        XCTAssertEqual(data["sdkAction"] as? String, "NONE")
        XCTAssertEqual(data["configVersion"] as? Int, 5)
        // Nested like the server's answer: diResult { signals { ... }, recommendedAction }.
        let diResult = try XCTUnwrap(data["diResult"] as? [String: Any])
        XCTAssertEqual(diResult["recommendedAction"] as? String, "CHECK_NETWORK")
        let signals = try XCTUnwrap(diResult["signals"] as? [String: Any])
        XCTAssertEqual(signals["status"] as? String, "SUCCESS")
        XCTAssertEqual(signals["deviceId"] as? String, "dev1")
        let risk = try XCTUnwrap(signals["riskAssessment"] as? [String: Any])
        XCTAssertEqual(risk["sessionRiskLevel"] as? String, "HIGH")
        XCTAssertNil(risk["deviceRiskLevel"])
        let flags = try XCTUnwrap(risk["flags"] as? [String: Any])
        XCTAssertEqual(flags["isJailBroken"] as? Bool, true)
        XCTAssertEqual(flags["isVpn"] as? Bool, false)
        XCTAssertEqual(flags["onCall"] as? Bool, true)
        XCTAssertEqual((signals["networkContext"] as? [String: Any])?["ipAddress"] as? String, "1.2.3.4")
        XCTAssertNil((signals["networkContext"] as? [String: Any])?["isp"])
        XCTAssertEqual((signals["deviceContext"] as? [String: Any])?["os"] as? String, "IOS")
        // Valid JSON for the Objective-C dictionary and the host's logging.
        XCTAssertTrue(JSONSerialization.isValidJSONObject(data))
    }

    func testDiConfigParsesSavedConfig() throws {
        let json = """
        {"ver":4,"iat":1732350000,"exp":1732353600,"appId":"APP123","monitoring":true,"protect":true,
         "protectSignals":["rooted","emulator"],
         "triggers":{"enabled":["FOREGROUND","HEARTBEAT","VPN_CHANGE"],"heartbeatSeconds":15},
         "debounceSeconds":15,"timeouts":{"getDiMs":1500},
         "protectMessage":{"en":"This app cannot continue on this device."}}
        """
        let config = try JSONDecoder().decode(DiConfigResponse.self, from: Data(json.utf8)).toDiConfig(fallbackVersion: 0)
        var expected = DiConfig()
        expected.version = 4
        expected.issuedAt = 1_732_350_000
        expected.expiresAt = 1_732_353_600
        expected.appId = "APP123"
        expected.monitoringEnabled = true
        expected.protectEnabled = true
        expected.protectSignals = ["rooted", "emulator"]
        // VPN_CHANGE has no listener yet, so it is dropped.
        expected.enabledTriggers = [.FOREGROUND, .HEARTBEAT]
        expected.heartbeatSeconds = 15
        expected.debounceSeconds = 15
        expected.getDiTimeoutMs = 1500
        expected.protectMessages = ["en": "This app cannot continue on this device."]
        XCTAssertEqual(config, expected)
        XCTAssertEqual(config.protectMessage(for: "hi"), "This app cannot continue on this device.")
        XCTAssertTrue(config.isExpired(now: 1_732_353_600))
        XCTAssertFalse(config.isExpired(now: 1_732_353_599))
    }

    func testDiConfigDropsUnknownTriggersAndDuplicateSignals() throws {
        let json = #"{"protectSignals":["rooted","jailbroken","some_future_signal","rooted"],"triggers":{"enabled":["FOREGROUND","HEARTBEAT","VPN_CHANGE","SOME_FUTURE_TRIGGER"]}}"#
        let config = try JSONDecoder().decode(DiConfigResponse.self, from: Data(json.utf8)).toDiConfig(fallbackVersion: 0)
        XCTAssertEqual(config.protectSignals, ["rooted", "jailbroken", "some_future_signal"])
        XCTAssertEqual(config.enabledTriggers, MonitoringTrigger.allCases)
    }

    func testDiConfigNoSavedConfigMatchesDefaults() throws {
        let json = #"{"ver":0,"monitoring":false,"protect":false,"protectSignals":[],"triggers":{"enabled":[],"heartbeatSeconds":60},"debounceSeconds":15,"timeouts":{"getDiMs":1500}}"#
        let config = try JSONDecoder().decode(DiConfigResponse.self, from: Data(json.utf8)).toDiConfig(fallbackVersion: 2)
        XCTAssertEqual(config, DiConfig())
    }

    func testDiConfigEmptyResponseUsesServerDefaults() throws {
        let config = try JSONDecoder().decode(DiConfigResponse.self, from: Data("{}".utf8)).toDiConfig(fallbackVersion: 2)
        var expected = DiConfig()
        expected.version = 2
        XCTAssertEqual(config, expected)
        XCTAssertFalse(config.isExpired(now: Int64.max))
    }

    func testSavedConfigRoundTripsThroughCodable() throws {
        var config = DiConfig()
        config.version = 7
        config.enabledTriggers = [.HEARTBEAT]
        config.protectMessages = ["en": "bye"]
        let decoded = try JSONDecoder().decode(DiConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded, config)
    }

    func testPinningAndTlsFailuresAreNotTreatedAsOffline() {
        XCTAssertTrue(DeviceIntelligenceManager.isServerUnreachable(URLError(.notConnectedToInternet)))
        XCTAssertTrue(DeviceIntelligenceManager.isServerUnreachable(DIError(step: .DEVICE_CHECK, message: "x", underlying: URLError(.timedOut))))
        XCTAssertTrue(DeviceIntelligenceManager.isServerUnreachable(DIError(step: .NETWORK, message: "No internet connection")))
        // A pin mismatch cancels the TLS challenge, so it arrives as URLError.cancelled.
        XCTAssertFalse(DeviceIntelligenceManager.isServerUnreachable(DIError(step: .DEVICE_CHECK, message: "x", underlying: URLError(.cancelled))))
        XCTAssertFalse(DeviceIntelligenceManager.isServerUnreachable(URLError(.serverCertificateUntrusted)))
        XCTAssertFalse(DeviceIntelligenceManager.isServerUnreachable(DIError(step: .DEVICE_CHECK, message: "x", httpCode: 503)))
    }

    func testNoInternetIsFoundThroughWrappedErrors() {
        let wrapped = DIError(step: .ATTESTATION, message: "x",
                              underlying: DeviceKeyError(code: .CHALLENGE_FAILED, message: "y", underlying: URLError(.notConnectedToInternet)))
        XCTAssertTrue(NetworkMonitor.shared.isNoInternet(wrapped))
        XCTAssertFalse(NetworkMonitor.shared.isNoInternet(DIError(step: .CONFIG, message: "x", httpCode: 500)))
    }
}

final class MonitoringPolicyTests: XCTestCase {

    private var config: DiConfig {
        var config = DiConfig()
        config.monitoringEnabled = true
        config.enabledTriggers = [.FOREGROUND, .HEARTBEAT]
        config.heartbeatSeconds = 15
        config.debounceSeconds = 15
        return config
    }

    func testTriggerRunsOnlyWhenMonitoringIsOnAndItIsEnabled() {
        XCTAssertTrue(MonitoringPolicy.isEnabled(config, .FOREGROUND))
        XCTAssertTrue(MonitoringPolicy.isEnabled(config, .HEARTBEAT))
        var off = config
        off.monitoringEnabled = false
        XCTAssertFalse(MonitoringPolicy.isEnabled(off, .FOREGROUND))
        var foregroundOnly = config
        foregroundOnly.enabledTriggers = [.FOREGROUND]
        XCTAssertFalse(MonitoringPolicy.isEnabled(foregroundOnly, .HEARTBEAT))
    }

    func testChecksCloserThanDebounceAreSkipped() {
        XCTAssertFalse(MonitoringPolicy.isDebounced(now: 1_000, lastCheckAt: 0, config: config))
        XCTAssertTrue(MonitoringPolicy.isDebounced(now: 15_999, lastCheckAt: 1_000, config: config))
        XCTAssertFalse(MonitoringPolicy.isDebounced(now: 16_000, lastCheckAt: 1_000, config: config))
    }
}

/// Going to the background stops all monitoring work at once (real time, 1 s heartbeat).
@MainActor
final class ProtectMonitorTests: XCTestCase {

    private actor Recorder {
        var checks: [MonitoringTrigger] = []
        func add(_ trigger: MonitoringTrigger) { checks.append(trigger) }
    }

    private func config(_ triggers: MonitoringTrigger...) -> DiConfig {
        var config = DiConfig()
        config.monitoringEnabled = true
        config.enabledTriggers = triggers
        config.heartbeatSeconds = 1
        config.debounceSeconds = 0
        return config
    }

    private func monitor(_ config: DiConfig, recorder: Recorder,
                         check: @escaping @Sendable (MonitoringTrigger) async -> Void = { _ in }) -> ProtectMonitor {
        ProtectMonitor(
            loadConfig: { config },
            check: { trigger, _ in
                await recorder.add(trigger)
                await check(trigger)
            },
            isInForeground: { false }
        )
    }

    private func sleep(ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }

    func testBackgroundDuringForegroundCheckCancelsItAndNoHeartbeatStarts() async {
        let recorder = Recorder()
        let started = expectation(description: "check started")
        let cancelled = expectation(description: "check cancelled")
        let monitor = self.monitor(config(.FOREGROUND, .HEARTBEAT), recorder: recorder) { _ in
            started.fulfill()
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 10_000_000) }
            cancelled.fulfill()
        }
        monitor.onForeground()
        await fulfillment(of: [started], timeout: 1)
        monitor.onBackground()
        await fulfillment(of: [cancelled], timeout: 1)
        await sleep(ms: 1_500) // longer than heartbeatSeconds
        let checks = await recorder.checks
        XCTAssertEqual(checks, [.FOREGROUND])
    }

    func testBackgroundDuringHeartbeatWaitStopsHeartbeat() async {
        let recorder = Recorder()
        let monitor = self.monitor(config(.HEARTBEAT), recorder: recorder)
        monitor.onForeground()
        await sleep(ms: 300)
        monitor.onBackground()
        await sleep(ms: 1_500)
        let checks = await recorder.checks
        XCTAssertTrue(checks.isEmpty)
    }

    func testHeartbeatRunsWhileInForeground() async {
        let recorder = Recorder()
        let monitor = self.monitor(config(.HEARTBEAT), recorder: recorder)
        monitor.onForeground()
        await sleep(ms: 1_400)
        monitor.onBackground()
        let checks = await recorder.checks
        XCTAssertEqual(checks, [.HEARTBEAT])
    }

    /// What `DeviceIntelligenceManager.stopMonitoring()` / `getDI` do: while stopped, `loadConfig` gives no config
    /// and the monitor is told its config changed, so a waiting heartbeat stops at once; clearing it resumes.
    func testStoppedMonitoringStopsHeartbeatAndGetDIResumesIt() async {
        final class StopFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var stopped = false
            var value: Bool {
                get { lock.lock(); defer { lock.unlock() }; return stopped }
                set { lock.lock(); stopped = newValue; lock.unlock() }
            }
        }
        let recorder = Recorder()
        let flag = StopFlag()
        let config = self.config(.HEARTBEAT)
        let monitor = ProtectMonitor(
            loadConfig: { flag.value ? nil : config },
            check: { trigger, _ in await recorder.add(trigger) },
            isInForeground: { false }
        )
        XCTAssertTrue(monitor.start())
        monitor.onForeground()
        await sleep(ms: 300)
        flag.value = true           // stopMonitoring()
        monitor.onConfigChanged()
        await sleep(ms: 1_500)      // longer than heartbeatSeconds
        let whileStopped = await recorder.checks
        XCTAssertTrue(whileStopped.isEmpty)

        flag.value = false          // getDI
        monitor.onConfigChanged()
        await sleep(ms: 1_400)
        monitor.onBackground()
        let afterResume = await recorder.checks
        XCTAssertEqual(afterResume, [.HEARTBEAT])
    }

    func testHeartbeatTurnedOnDuringTheForegroundCheckStartsAfterIt() async {
        let recorder = Recorder()
        let holder = ConfigHolder(config(.FOREGROUND))
        let release = expectation(description: "check started")
        let monitor = ProtectMonitor(
            loadConfig: { holder.config },
            check: { trigger, _ in
                await recorder.add(trigger)
                if trigger == .FOREGROUND {
                    release.fulfill()
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            },
            isInForeground: { false }
        )
        XCTAssertTrue(monitor.start())
        monitor.onForeground()
        await fulfillment(of: [release], timeout: 1)
        // A fresh config turns HEARTBEAT on while the FOREGROUND check runs.
        holder.config = config(.FOREGROUND, .HEARTBEAT)
        monitor.onConfigChanged()
        await sleep(ms: 1_600)
        monitor.onBackground()
        let checks = await recorder.checks
        XCTAssertEqual(checks.first, .FOREGROUND)
        XCTAssertTrue(checks.contains(.HEARTBEAT))
    }

    func testFreshConfigWakesWaitingHeartbeat() async {
        let recorder = Recorder()
        var config = self.config(.HEARTBEAT)
        config.heartbeatSeconds = 30
        let monitor = self.monitor(config, recorder: recorder)
        XCTAssertTrue(monitor.start())
        XCTAssertFalse(monitor.start())
        monitor.onForeground()
        await sleep(ms: 200)
        // Waking re-reads the (unchanged) config and waits again: no extra check, nothing hangs.
        monitor.onConfigChanged()
        await sleep(ms: 200)
        monitor.onBackground()
        let checks = await recorder.checks
        XCTAssertTrue(checks.isEmpty)
    }
}

private final class ConfigHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var value: DiConfig
    init(_ config: DiConfig) { value = config }
    var config: DiConfig {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

private final class FakeDiRepository: DiRepositoryProtocol, @unchecked Sendable {
    let response: [String: Any]
    init(response: [String: Any]) { self.response = response }
    func diBootstrap(body: [String: Any]) async throws -> DiBootstrapResponse { throw DIError(step: .BOOTSTRAP, message: "unused") }
    func diConfig() async throws -> DiConfigResponse { throw DIError(step: .CONFIG, message: "unused") }
    func deviceCheck(body: [String: Any]) async throws -> [String: Any] { response }
    func retrySslPinning() async -> Bool { true }
}
