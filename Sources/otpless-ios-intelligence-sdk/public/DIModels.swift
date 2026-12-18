import Foundation

/// Input for `OTPlessIntelligence.getDI(request:)`.
///
/// `intent`, `userRef` and `contextHash` are what the merchant backend binds on when it looks up the returned
/// `dfrId`, so send exactly the values the backend will send. All fields are optional.
public struct DIRequest: Sendable {
    public let intent: String?
    public let userRef: String?
    public let contextHash: String?
    public let authRequestId: String?
    public let updateInfo: UpdateInfo?

    public init(
        intent: String? = nil,
        userRef: String? = nil,
        contextHash: String? = nil,
        authRequestId: String? = nil,
        updateInfo: UpdateInfo? = nil
    ) {
        self.intent = intent
        self.userRef = userRef
        self.contextHash = contextHash
        self.authRequestId = authRequestId
        self.updateInfo = updateInfo
    }
}

/// Result of a DI check: the `sdk/v2/device-fingerprint` response as the server sends it, in `data`, so fields
/// the server adds reach the host app without an SDK release. Read every field from `data`: `dfrId`, `sdkAction`,
/// `configVersion`, `protectMessage` at the top level, and the DI result nested as `diResult { signals { status,
/// deviceId, riskAssessment { flags, sessionRiskLevel, deviceRiskLevel }, deviceContext, networkContext }, score,
/// riskBand, reasonCodes, recommendedAction }`.
///
/// When the server couldn't be reached, it is the intelligence result built on the device with the same nesting, an
/// empty `dfrId` and `diResult.recommendedAction = CHECK_NETWORK`.
/// `dfrId`: pass it to your backend; it is valid for 2 minutes and single use.
public struct DIResponse: @unchecked Sendable, CustomStringConvertible {
    public let data: [String: Any]

    public init(data: [String: Any]) {
        self.data = data
    }

    /// Server's action: `NONE` or `KILL`. Internal: monitoring acts on it, an on-demand check never kills.
    internal var sdkAction: String {
        (data["sdkAction"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? Self.sdkActionNone
    }

    internal static let sdkActionNone = "NONE"
    internal static let sdkActionKill = "KILL"

    /// Dictionary form for Objective-C callers: `data` as it is.
    public func toDictionary() -> [String: Any] { data }

    public var description: String { "DIResponse(\(data))" }
}

// MARK: - Error

/// Failure of `OTPlessIntelligence.getDI(request:)`.
///
/// - `step`: which step failed. `NETWORK`: no internet, or device setup did not finish in time; setup carries on
///   and a later call can succeed. Also sent to the monitor callback for a monitoring check that couldn't reach the
///   server (monitoring carries on).
/// - `httpCode`: HTTP status when the server answered.
/// - `errorCode`: backend `errorCode` (e.g. `P7405`) when the server sent one.
public struct DIError: Error, LocalizedError, @unchecked Sendable {
    public enum Step: String, Sendable, CaseIterable {
        case UNSUPPORTED, NOT_INITIALIZED, NETWORK, ATTESTATION, BOOTSTRAP, CONFIG, INTELLIGENCE_INIT,
             INTELLIGENCE_FETCH, DEVICE_CHECK
    }

    public let step: Step
    public let message: String
    public let httpCode: Int?
    public let errorCode: String?
    /// The original error (e.g. a `URLError`), if any.
    public let underlying: Error?

    public init(step: Step, message: String, httpCode: Int? = nil, errorCode: String? = nil, underlying: Error? = nil) {
        self.step = step
        self.message = message
        self.httpCode = httpCode
        self.errorCode = errorCode
        self.underlying = underlying
    }

    public var errorDescription: String? { message }

    public static let errorDomain = "OTPlessIntelligence.DIError"

    /// NSError for Objective-C callers: code is the step's index, userInfo carries `step`, `httpCode`, `errorCode`.
    public var nsError: NSError {
        var info: [String: Any] = [NSLocalizedDescriptionKey: message, "step": step.rawValue]
        if let httpCode = httpCode { info["httpCode"] = httpCode }
        if let errorCode = errorCode { info["errorCode"] = errorCode }
        return NSError(domain: Self.errorDomain, code: Step.allCases.firstIndex(of: step) ?? -1, userInfo: info)
    }
}
