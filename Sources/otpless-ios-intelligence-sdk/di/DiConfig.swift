import Foundation
import OtplessEventIO

/// Monitoring triggers the SDK runs (`triggers.enabled` in `GET /di/config`). Other values the server may send
/// (VPN_CHANGE, ACCESSIBILITY_CHANGE, ...) have no listeners yet, so they are dropped while parsing; those states are
/// still caught through `protectSignals` at the next heartbeat.
internal enum MonitoringTrigger: String, Codable, CaseIterable, Sendable {
    case FOREGROUND
    case HEARTBEAT
}

/// App's Watch settings from `GET /di/config`, with missing fields set to the server's defaults (an app with no
/// config saved gets exactly these). The server enforces the ranges and the rules forced while Protect is on.
internal struct DiConfig: Codable, Equatable, Sendable {
    /// Sent back as `configVersion` on every device check.
    var version: Int = 0
    /// Epoch seconds the version was saved.
    var issuedAt: Int64 = 0
    /// Epoch seconds this answer is valid until; 0 when unknown.
    var expiresAt: Int64 = 0
    var appId: String?
    var monitoringEnabled = false
    /// Device check may return KILL.
    var protectEnabled = false
    /// Signals that cause a kill when true (hooking is always included and never listed).
    var protectSignals: [String] = []
    var enabledTriggers: [MonitoringTrigger] = []
    var heartbeatSeconds = 60
    var debounceSeconds = 15
    var getDiTimeoutMs: Int64 = 1500
    /// Language code → text shown on a kill.
    var protectMessages: [String: String] = [:]

    /// True once `expiresAt` has passed; a config without an expiry never expires.
    func isExpired(now: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
        expiresAt >= 1 && expiresAt <= now
    }

    /// The kill message for `language`, else English.
    func protectMessage(for language: String) -> String? {
        protectMessages[language] ?? protectMessages["en"]
    }
}

internal struct BootstrapData: Sendable, CustomStringConvertible {
    let intelligenceClientId: String
    let secret: String
    let configVersion: Int

    // Never print the secret.
    var description: String { "BootstrapData(intelligenceClientId=\(intelligenceClientId), configVersion=\(configVersion))" }
}

// MARK: - Wire models (response fields are optional: a missing field arrives as nil)

internal struct DiBootstrapResponse: Decodable {
    let intelligenceClientId: String?
    let secret: String?
    let configVersion: Int?
}

internal struct DiConfigResponse: Decodable {
    struct Triggers: Decodable {
        // Strings, so values this SDK has no trigger for are dropped instead of failing the decode.
        let enabled: [String]?
        let heartbeatSeconds: Int?
    }

    struct Timeouts: Decodable {
        let getDiMs: Int64?
    }

    let ver: Int?
    let iat: Int64?
    let exp: Int64?
    let appId: String?
    let monitoring: Bool?
    let protect: Bool?
    let protectSignals: [String]?
    let triggers: Triggers?
    let debounceSeconds: Int?
    let timeouts: Timeouts?
    let protectMessage: [String: String]?

    /// Fills missing fields with the server defaults; `fallbackVersion` is used when `ver` is absent.
    func toDiConfig(fallbackVersion: Int) -> DiConfig {
        let defaults = DiConfig()
        var config = DiConfig()
        config.version = ver ?? fallbackVersion
        config.issuedAt = iat ?? defaults.issuedAt
        config.expiresAt = exp ?? defaults.expiresAt
        config.appId = (appId?.isEmpty ?? true) ? nil : appId
        config.monitoringEnabled = monitoring ?? defaults.monitoringEnabled
        config.protectEnabled = protect ?? defaults.protectEnabled
        config.protectSignals = (protectSignals ?? []).uniqued()
        config.enabledTriggers = (triggers?.enabled ?? []).compactMap(MonitoringTrigger.init(rawValue:)).uniqued()
        config.heartbeatSeconds = triggers?.heartbeatSeconds ?? defaults.heartbeatSeconds
        config.debounceSeconds = debounceSeconds ?? defaults.debounceSeconds
        config.getDiTimeoutMs = timeouts?.getDiMs ?? defaults.getDiTimeoutMs
        config.protectMessages = protectMessage ?? [:]
        return config
    }
}

internal struct DiErrorResponse: Decodable {
    let message: String?
    let errorCode: String?
}

/// Request bodies are built as JSON objects with nil fields left out, so the bytes signed are the bytes sent.
internal enum DiRequestBody {

    static func bootstrap(packageName: String, installId: String) -> [String: Any] {
        [
            "platform": "IOS",
            "packageName": packageName,
            // Android sends the APK signing certificate hash; iOS has no equivalent, so this stays empty.
            "signingCertSha256": "",
            "installId": installId
        ]
    }

    static func deviceCheck(
        data: [String: Any],
        trigger: String,
        configVersion: Int,
        protectEnabled: Bool,
        request: DIRequest
    ) -> [String: Any] {
        var body: [String: Any] = [
            "data": data,
            "trigger": trigger,
            "configVersion": configVersion,
            "protectEnabled": protectEnabled
        ]
        body["intent"] = request.intent
        body["userRef"] = request.userRef
        body["contextHash"] = request.contextHash
        body["authRequestId"] = request.authRequestId
        // Installation and session tracking ids, as sent with the v1 push.
        body["inId"] = OtplessEventIO.trackingIds.installationId
        body["tsId"] = OtplessEventIO.trackingIds.sessionId
        return body
    }

    static func encode(_ body: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }
}

internal extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
