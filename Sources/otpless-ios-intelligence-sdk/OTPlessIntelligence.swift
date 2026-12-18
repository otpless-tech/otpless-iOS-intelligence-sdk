import Foundation
#if canImport(UIKit)
import UIKit
#endif
@_implementationOnly import IdentityFraud
import OtplessEventIO

// MARK: - Public Error Type

public enum OTPlessIntelligenceError: Error {
    /// `initialize(appId:)` was never successfully called
    case notConfigured

    /// SDK returned an error
    case intelligenceError(requestId: String, message: String)

    /// Unexpected nil / inconsistent state
    case unknown
}

// MARK: - OTPlessIntelligence (Public Facade)

@objc public final class OTPlessIntelligence: NSObject, @unchecked Sendable {

    @objc public static let shared = OTPlessIntelligence()
    private let appIdLock = NSLock()
    private var storedAppId = ""
    /// The app id from `initialize`; read from many threads (signing headers, storage, events), so it is locked.
    var merchantAppId: String {
        appIdLock.lock(); defer { appIdLock.unlock() }
        return storedAppId
    }
    override init() {}

    // MARK: - Initialize

    /// Initialises the SDK.
    ///
    /// Bootstraps `OtplessEventIO`, then runs device setup in the background: registers the device key, fetches
    /// the intelligence credential (`/di/bootstrap`) and the DI config (`/di/config`), and initialises the
    /// IdentityFraud engine. On later launches the cached credential lets the engine start at once, and a saved
    /// config starts monitoring right away. Offline, setup waits for the network.
    ///
    /// Equivalent of Android `OtplessDeviceIntelligence.initialize(context, creds)`.
    @available(iOS 15.0, *)
    @objc(initializeWithAppId:completion:)
    public func initialize(
        appId: String,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        guard !appId.isEmpty else {
            completion(false)
            return
        }
        // The first app id stays for the process: device setup, signing keys and storage are tied to it, so switching
        // midway would sign with one app id against another's registration.
        appIdLock.lock()
        let previous = storedAppId
        if previous.isEmpty { storedAppId = appId }
        appIdLock.unlock()
        if !previous.isEmpty && previous != appId {
            OTPlessLogger.log("initialize: already initialised with another app id; restart the app to change it", level: .error)
            completion(false)
            return
        }

        OtplessEventIO.shared.initialize(appId: appId)
        IntelligenceEvents.initializeCalled()
        OtplessEventIO.shared.pushDeviceEvent(
            sdkVersion: OTPlessIntelligence.sdkVersion,
            platform: "otpless-intelligence-sdk(ios)"
        )

        DeviceIntelligenceManager.shared.initialize(completion: completion)
    }

    /// Whether `initialize(appId:completion:)` has succeeded.
    /// Equivalent of Android `OtplessDeviceIntelligence.isInit`.
    @objc public var isInitialized: Bool {
        DeviceIntelligenceManager.shared.sdkInitialized
    }

    /// Hard-coded SDK version. Bump in lockstep with `OTPlessIntelligence.podspec`.
    internal static let sdkVersion = "2.1.0"

    // MARK: - Fetch Intelligence

    /// Fetches device intelligence signals and pushes them to OTPless.
    ///
    /// ObjC-visible callback form. Swift callers can also use the `async throws`
    /// variant below for richer error information.
    ///
    /// Equivalent of Android `OtplessDeviceIntelligence.getIntelligenceAsync(params:updateInfo:callback:)`.
    ///
    /// - Parameters:
    ///   - params: Optional per-call map. Every entry is forwarded into the push
    ///     payload verbatim, except for SDK-reserved keys (`data`, `status`,
    ///     `requestId`, `message`, plus SDK-set `tsId`, `inId`, `platform`, `appId`).
    ///     Typical keys: `"state"`, `"rsId"`. Values are never persisted across calls.
    ///   - updateInfo: Optional dictionary with keys `userId`, `phoneNumber`,
    ///     `merchantId`, `phoneInputType`, `otpInputType`, `userEventType`,
    ///     `additionalInput`. Enum-typed fields take raw-value strings matching
    ///     the case names on `PhoneInputType` / `OtpInputType` / `UserEventType`
    ///     (e.g. `"MANUAL"`, `"COPY_PASTED"`, `"LOGIN"`). Unknown keys and
    ///     invalid enum strings are silently dropped.
    ///   - completion: Called on a background thread with
    ///     `(success, dfrId, intelligenceResponse, errorMessage)`. On success
    ///     `intelligenceResponse` may still be nil if the server omitted it.
    ///     Dispatch to main before UI updates.
    @available(iOS 15.0, *)
    @objc(fetchIntelligenceWithParams:updateInfo:completion:)
    public func fetchIntelligence(
        params: [String: String]?,
        updateInfo: [String: Any]?,
        completion: @escaping @Sendable (Bool, String?, NSDictionary?, String?) -> Void
    ) {
        IntelligenceEvents.getIntelligenceAsyncCalled()
        let typedInfo = UpdateInfo.from(dictionary: updateInfo)
        fetchIntelligenceInternal(params: params, updateInfo: typedInfo) { result in
            switch result {
            case .success(let response):
                completion(true, response.dfrId, response.intelligenceResponse.map { $0 as NSDictionary }, nil)
            case .failure(let error):
                let message: String
                switch error {
                case .notConfigured:
                    message = "SDK not initialised"
                case .intelligenceError(_, let msg):
                    message = msg
                case .unknown:
                    message = "Unknown intelligence error"
                }
                completion(false, nil, nil, message)
            }
        }
    }

    /// Async/await variant of `fetchIntelligence`.
    ///
    /// Equivalent of Android `OtplessDeviceIntelligence.getIntelligence(updateInfo:)` (suspend fun).
    @available(iOS 15.0, *)
    public func fetchIntelligence(
        params: [String: String]? = nil,
        updateInfo: UpdateInfo? = nil
    ) async throws -> IntelligenceApiResponse {
        IntelligenceEvents.getIntelligenceCalled()
        return try await withCheckedThrowingContinuation { continuation in
            fetchIntelligenceInternal(params: params, updateInfo: updateInfo) { result in
                switch result {
                case .success(let response): continuation.resume(returning: response)
                case .failure(let error):    continuation.resume(throwing: error)
                }
            }
        }
    }

    // Shared pipeline for both the ObjC callback form and the async form.
    // Kept internal to preserve the typed `UpdateInfo` / `Result` shape for the
    // async wrapper without exposing a second Swift-only public callback method.
    @available(iOS 15.0, *)
    private func fetchIntelligenceInternal(
        params: [String: String]?,
        updateInfo: UpdateInfo?,
        completion: @escaping @Sendable (Result<IntelligenceApiResponse, OTPlessIntelligenceError>) -> Void
    ) {
        // Waits for the intelligence init (started by initialize) instead of failing while it is still running.
        guard !merchantAppId.isEmpty else {
            IntelligenceEvents.requestIntelligenceInitFailed()
            completion(.failure(.notConfigured))
            return
        }
        DeviceIntelligenceManager.shared.getScore(params: params, updateInfo: updateInfo) { response, error, apiResponse in
            // The push's answer decides, as on Android: a dfrId is a success even if the fetch itself failed.
            if let apiResponse {
                completion(.success(apiResponse))
            } else if response != nil {
                completion(.failure(
                    .intelligenceError(requestId: OtplessEventIO.shared.trackingIds.sessionId, message: "Failed to push intelligence data to server")
                ))
            } else if let error {
                completion(.failure(.intelligenceError(requestId: error.requestId, message: error.errorMessage)))
            } else {
                completion(.failure(.intelligenceError(requestId: OtplessEventIO.shared.trackingIds.sessionId, message: "Unknown intelligence error")))
            }
        }
    }

    // MARK: - Device intelligence (getDI)

    /// On-demand device check over the attested, signed API. Returns the server's response as it is, in
    /// `DIResponse.data` (`dfrId` for your backend's decision lookup, `riskAssessment`, ...). Never kills the app,
    /// whatever the server's Protect settings.
    ///
    /// Intelligence is fetched first (after at most 2 s for its init, limited to the config's `getDiMs`) and its
    /// result, or its failure, is sent to the server. If the server can't be reached (no internet, a timeout, device
    /// setup not finished in time), returns the intelligence result built on the device in the same shape, with an
    /// empty `dfrId` and `recommendedAction = CHECK_NETWORK`; if intelligence failed too, throws `INTELLIGENCE_FETCH`.
    /// Any answer from the server (an HTTP error, a rejected attestation) is thrown as a `DIError`.
    /// Also starts background monitoring again if it was stopped with `stopMonitoring()` and the backend config has
    /// it on. Equivalent of Android `OtplessDeviceIntelligence.getDI(request)`.
    @available(iOS 15.0, *)
    public func getDI(request: DIRequest = DIRequest()) async throws -> DIResponse {
        IntelligenceEvents.getDICalled()
        do {
            let response = try await DeviceIntelligenceManager.shared.getDI(request)
            IntelligenceEvents.getDIResult(success: true)
            return response
        } catch let error as DIError {
            IntelligenceEvents.getDIResult(success: false, step: error.step.rawValue, httpCode: error.httpCode, errorCode: error.errorCode)
            throw error
        } catch {
            IntelligenceEvents.getDIResult(success: false, step: "UNKNOWN")
            throw error
        }
    }

    /// Objective-C form of `getDI(request:)`. `completion` gets `DIResponse.toDictionary()` on success, or an
    /// `NSError` in `DIError.errorDomain` (userInfo: `step`, `httpCode`, `errorCode`). Called on a background thread.
    @available(iOS 15.0, *)
    @objc(getDIWithIntent:userRef:contextHash:authRequestId:updateInfo:completion:)
    public func getDI(
        intent: String?,
        userRef: String?,
        contextHash: String?,
        authRequestId: String?,
        updateInfo: [String: Any]?,
        completion: @escaping @Sendable (NSDictionary?, NSError?) -> Void
    ) {
        let request = DIRequest(
            intent: intent, userRef: userRef, contextHash: contextHash, authRequestId: authRequestId,
            updateInfo: UpdateInfo.from(dictionary: updateInfo)
        )
        Task {
            do {
                let response = try await getDI(request: request)
                completion(response.toDictionary() as NSDictionary, nil)
            } catch let error as DIError {
                completion(nil, error.nsError)
            } catch {
                completion(nil, error as NSError)
            }
        }
    }

    /// Sets the callback for background monitoring (FOREGROUND / HEARTBEAT checks):
    /// - `.success`: a check got `sdkAction: NONE` from the server (on KILL the app is terminated instead), with that
    ///   check's `DIResponse` (the server's response in `data`).
    /// - `.failure` with step `NETWORK`: a check couldn't reach the server (offline); monitoring carries on.
    /// - `.failure` with another step: monitoring was terminated because device setup failed (`step` e.g.
    ///   ATTESTATION, BOOTSTRAP). A later `getDI` can start setup again.
    /// Called on a background thread. Pass nil to remove it. Not called for `getDI`, which returns its result
    /// directly. Equivalent of Android `OtplessDeviceIntelligence.setMonitorCallback`.
    public func setMonitorCallback(_ callback: (@Sendable (Result<DIResponse, DIError>) -> Void)?) {
        DeviceIntelligenceManager.shared.setMonitorCallback(callback)
    }

    /// Objective-C form of `setMonitorCallback(_:)`: the block gets `DIResponse.toDictionary()` on success, or an
    /// `NSError` in `DIError.errorDomain` (userInfo: `step`, `httpCode`, `errorCode`) when monitoring was terminated.
    @objc(setMonitorCallback:)
    public func setMonitorCallbackObjC(_ callback: (@Sendable (NSDictionary?, NSError?) -> Void)?) {
        guard let callback = callback else {
            DeviceIntelligenceManager.shared.setMonitorCallback(nil)
            return
        }
        DeviceIntelligenceManager.shared.setMonitorCallback { result in
            switch result {
            case .success(let response): callback(response.toDictionary() as NSDictionary, nil)
            case .failure(let error): callback(nil, error.nsError)
            }
        }
    }

    /// Stops background monitoring (FOREGROUND / HEARTBEAT checks, and with them Protect's KILL), e.g. once the
    /// screen that needed it is left. The next `getDI` starts it again if the backend config has monitoring on.
    /// Equivalent of Android `OtplessDeviceIntelligence.stopMonitoring()`.
    @objc public func stopMonitoring() {
        DeviceIntelligenceManager.shared.stopMonitoring()
    }

    // MARK: - Intelligence state

    /// Applies `state` to the intelligence SDK: user info, or screen capture protection for a view controller.
    /// Calls made before the SDK has started are kept and applied once it does.
    /// Equivalent of Android `OtplessDeviceIntelligence.updateIntelligenceState(state)`.
    public func updateIntelligenceState(_ state: IntelligenceState) {
        DeviceIntelligenceManager.shared.updateIntelligenceState(state)
    }

    /// Objective-C form of `updateIntelligenceState(.info(_:))`: `updateInfo` in the `UpdateInfo` dictionary form.
    @objc(updateIntelligenceInfo:)
    public func updateIntelligenceInfo(_ updateInfo: [String: Any]) {
        guard let info = UpdateInfo.from(dictionary: updateInfo) else { return }
        updateIntelligenceState(.info(info))
    }

    #if canImport(UIKit)
    /// Objective-C form of `updateIntelligenceState(.screenProtection(...))`.
    @objc(setScreenCaptureProtection:viewController:)
    public func setScreenCaptureProtection(_ startCapture: Bool, viewController: UIViewController) {
        updateIntelligenceState(.screenProtection(startCapture: startCapture, viewController: viewController))
    }
    #endif
}
