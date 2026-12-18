import Foundation
import OtplessEventIO

internal enum IntelligenceEvents {

    /// Central sink — every event built in this file goes through here.
    /// Call sites stay one line: `IntelligenceEvents.initializeCalled()`.
    private static func trackEvent(_ event: OtplessTrackEvent) {
        OtplessEventIO.shared.push(event)
    }

    // MARK: - CLIENT_TO_SDK

    static func initializeCalled() {
        trackEvent(OtplessTrackEvent(
            eventType: .CLIENT_TO_SDK,
            action: .REQUEST,
            eventName: EventNames.initializeCalled
        ))
    }

    static func getIntelligenceCalled() {
        trackEvent(OtplessTrackEvent(
            eventType: .CLIENT_TO_SDK,
            action: .REQUEST,
            eventName: EventNames.getIntelligenceCalled
        ))
    }

    /// The callback form (Android `getIntelligenceAsync`).
    static func getIntelligenceAsyncCalled() {
        trackEvent(OtplessTrackEvent(
            eventType: .CLIENT_TO_SDK,
            action: .REQUEST,
            eventName: EventNames.getIntelligenceAsyncCalled
        ))
    }

    // MARK: - SDK (internal flow)

    static func requestIntelligenceStart() {
        trackEvent(OtplessTrackEvent(
            eventType: .SDK,
            action: .REQUEST,
            eventName: EventNames.requestIntelligence,
            data: ["start": "fresh"]
        ))
    }

    static func requestIntelligenceInitFailed() {
        trackEvent(OtplessTrackEvent(
            eventType: .SDK,
            action: .RESPONSE,
            eventName: EventNames.requestIntelligence,
            data: ["result": "failed", "reason": "init sdk failed"]
        ))
    }

    static func requestIntelligenceResult(success: Bool) {
        trackEvent(OtplessTrackEvent(
            eventType: .SDK,
            action: .RESPONSE,
            eventName: EventNames.requestIntelligenceResult,
            data: ["result": success ? "success" : "failure"]
        ))
    }

    static func awaitingInit() {
        trackEvent(OtplessTrackEvent(
            eventType: .SDK,
            action: .RESPONSE,
            eventName: EventNames.awaitingInit
        ))
    }

    static func fetchIntelligenceRetry(delayMs: UInt64) {
        trackEvent(OtplessTrackEvent(
            eventType: .SDK,
            action: .RESPONSE,
            eventName: EventNames.fetchIntelligenceRetry,
            data: ["delay": delayMs]
        ))
    }

    // MARK: - IdentityFraud (Play) bridge

    static func initPlayIntelligence(result: Bool, responseTimeMs: Int) {
        trackEvent(OtplessTrackEvent(
            eventType: .SDK,
            action: .RESPONSE,
            eventName: EventNames.initPlayIntelligence,
            data: ["result": result, "responseTime": responseTimeMs]
        ))
    }

    static func fetchPlayIntelligenceResult(payload: [String: Any]) {
        trackEvent(OtplessTrackEvent(
            eventType: .SDK,
            action: .RESPONSE,
            eventName: EventNames.fetchPlayIntelligenceResult,
            data: payload
        ))
    }

    static func fetchPlayIntelligenceError(requestId: String, message: String) {
        trackEvent(OtplessTrackEvent(
            eventType: .SDK,
            action: .RESPONSE,
            eventName: EventNames.fetchPlayIntelligenceError,
            data: ["errorMessage": message, "requestId": requestId]
        ))
    }

    // MARK: - SDK_TO_OTPLESS (network)

    static func pushIntelligenceStart() {
        trackEvent(OtplessTrackEvent(
            eventType: .SDK_TO_OTPLESS,
            action: .REQUEST,
            eventName: EventNames.pushIntelligence
        ))
    }

    static func pushIntelligenceSuccess(response: IntelligenceApiResponse) {
        var payload: [String: Any] = ["dfrId": response.dfrId]
        if let inner = response.intelligenceResponse {
            payload["intelligenceResponse"] = inner
        }
        trackEvent(OtplessTrackEvent(
            eventType: .SDK_TO_OTPLESS,
            action: .RESPONSE,
            eventName: EventNames.pushIntelligence,
            data: payload
        ))
    }

    static func pushIntelligenceRetry(delayMs: UInt64, statusCode: Int?) {
        trackEvent(OtplessTrackEvent(
            eventType: .SDK_TO_OTPLESS,
            action: .RESPONSE,
            eventName: EventNames.pushIntelligenceRetry,
            url: ApiManager.PUSH_INTELLIGENCE_PATH,
            statusCode: statusCode,
            data: ["delay": delayMs]
        ))
    }

    static func pushIntelligenceFailed(statusCode: Int?) {
        trackEvent(OtplessTrackEvent(
            eventType: .SDK_TO_OTPLESS,
            action: .RESPONSE,
            eventName: EventNames.pushIntelligenceFailed,
            url: ApiManager.PUSH_INTELLIGENCE_PATH,
            statusCode: statusCode
        ))
    }

    // MARK: - SDK-level failure events

    static func getScoreFailed(reason: String) {
        trackEvent(OtplessTrackEvent(
            eventType: .SDK,
            action: .RESPONSE,
            eventName: EventNames.getScoreFailed,
            data: ["reason": reason]
        ))
    }

    // MARK: - DI phase 1

    /// Device-key registration as seen by this SDK (event-io tracks each raw attempt itself).
    static func deviceKeyRegister(attempt: Int, error: Error?) {
        var data: [String: Any] = ["attempt": attempt, "result": error == nil ? "success" : "failure"]
        let keyError = error as? DeviceKeyError
        if let keyError = keyError { data["step"] = keyError.code.rawValue }
        if let error = error { data["reason"] = error.localizedDescription }
        trackEvent(OtplessTrackEvent(
            eventType: .SDK,
            action: .RESPONSE,
            eventName: EventNames.deviceKeyRegister,
            data: data,
            errorCode: keyError?.serverErrorCode
        ))
    }

    static func getDICalled() {
        trackEvent(OtplessTrackEvent(eventType: .CLIENT_TO_SDK, action: .REQUEST, eventName: EventNames.getDICalled))
    }

    static func getDIResult(success: Bool, step: String? = nil, httpCode: Int? = nil, errorCode: String? = nil) {
        var data: [String: Any] = ["result": success ? "success" : "failure"]
        if let step = step { data["step"] = step }
        trackEvent(OtplessTrackEvent(
            eventType: .SDK,
            action: .RESPONSE,
            eventName: EventNames.getDIResult,
            statusCode: httpCode,
            data: data,
            errorCode: errorCode
        ))
    }

    static func protectSkipped(reason: String, trigger: String? = nil, step: String? = nil) {
        var data: [String: Any] = ["reason": reason]
        if let trigger = trigger { data["trigger"] = trigger }
        if let step = step { data["step"] = step }
        trackEvent(OtplessTrackEvent(eventType: .SDK, action: .RESPONSE, eventName: EventNames.protectCheckSkipped, data: data))
    }

    static func protectDeviceCheck(trigger: String, requestId: String) {
        trackEvent(OtplessTrackEvent(
            eventType: .SDK,
            action: .REQUEST,
            eventName: EventNames.protectDeviceCheck,
            data: ["trigger": trigger, "requestId": requestId]
        ))
    }

    static func protectResult(trigger: String, success: Bool, sdkAction: String? = nil, httpCode: Int? = nil, errorCode: String? = nil) {
        var data: [String: Any] = ["trigger": trigger, "result": success ? "success" : "failure"]
        if let sdkAction = sdkAction { data["sdkAction"] = sdkAction }
        trackEvent(OtplessTrackEvent(
            eventType: .SDK,
            action: .RESPONSE,
            eventName: EventNames.protectDeviceCheckResult,
            statusCode: httpCode,
            data: data,
            errorCode: errorCode
        ))
    }
}
