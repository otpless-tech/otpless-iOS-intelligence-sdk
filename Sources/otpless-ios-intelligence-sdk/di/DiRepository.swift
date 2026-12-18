import Foundation
import OtplessEventIO

/// Signed DI endpoints. Unlike the sdk/v1 calls, these reject requests without a device-key signature
/// (P7404/P7405). The signature covers the exact body bytes plus a one-time nonce and timestamp, so it is made per
/// request.
internal protocol DiRepositoryProtocol: Sendable {
    func diBootstrap(body: [String: Any]) async throws -> DiBootstrapResponse
    func diConfig() async throws -> DiConfigResponse
    /// The whole response as the server sends it (passed to the host app as `DIResponse.data`).
    func deviceCheck(body: [String: Any]) async throws -> [String: Any]
    /// Loads the SSL pin manifest again unless it is already loaded; returns whether pinning is ready.
    func retrySslPinning() async -> Bool
}

internal final class DiRepository: DiRepositoryProtocol, @unchecked Sendable {

    static let shared = DiRepository(apiManager: ApiManager(apiTimeout: 30))

    private let apiManager: ApiManager

    init(apiManager: ApiManager) {
        self.apiManager = apiManager
    }

    func retrySslPinning() async -> Bool {
        guard let pinning = SslPinningConfig.platformPinning else { return false }
        if pinning.isReady { return true }
        return await pinning.retry()
    }

    func diBootstrap(body: [String: Any]) async throws -> DiBootstrapResponse {
        let body = await withAppAttestInfo(body)
        return try await signedCall("POST", DiSigning.pathBootstrap, body: try encode(body, step: .BOOTSTRAP), step: .BOOTSTRAP)
    }

    func diConfig() async throws -> DiConfigResponse {
        try await signedCall("GET", DiSigning.pathConfig, body: Data(), step: .CONFIG)
    }

    func deviceCheck(body: [String: Any]) async throws -> [String: Any] {
        let body = await withAppAttestInfo(body)
        let data = try await signedData("POST", DiSigning.pathDeviceCheck, body: try encode(body, step: .DEVICE_CHECK), step: .DEVICE_CHECK)
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw DIError(step: .DEVICE_CHECK, message: "Device check returned no JSON object")
        }
        return json
    }

    /// Adds `appAttestInfo` (`status`, `keyId`, `assertion`, `challenge`) like the headless SDK's intent body. There
    /// is no transaction state here, so the challenge is a fresh UUID per request. Added before signing, so the
    /// request signature covers it too.
    private func withAppAttestInfo(_ body: [String: Any]) async -> [String: Any] {
        var body = body
        body["appAttestInfo"] = await DeviceKeyManager.service().appAttestInfo(challenge: UUID().uuidString.lowercased())
        return body
    }

    private func encode(_ body: [String: Any], step: DIError.Step) throws -> Data {
        do {
            return try DiRequestBody.encode(body)
        } catch {
            throw DIError(step: step, message: "Request body could not be encoded", underlying: error)
        }
    }

    /// Signs `body` for `method` `path`, sends it once, and maps the reply to `T` or `DIError`.
    private func signedCall<T: Decodable>(_ method: String, _ path: String, body: Data, step: DIError.Step) async throws -> T {
        let data = try await signedData(method, path, body: body, step: step)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw DIError(step: step, message: "\(method) \(path) failed: \(error.localizedDescription)", underlying: error)
        }
    }

    /// Signs `body` for `method` `path`, sends it once, and returns the reply's bytes, or throws `DIError`.
    private func signedData(_ method: String, _ path: String, body: Data, step: DIError.Step) async throws -> Data {
        let signature: SignatureHeaders
        do {
            signature = try await DeviceKeyManager.service().signRequest(SignableRequest(method: method, path: path, body: body))
        } catch {
            throw DIError(step: step, message: "Signing \(path) failed: \(error.localizedDescription)", underlying: error)
        }
        let headers = DiSigning.headers(appId: OTPlessIntelligence.shared.merchantAppId, signature: signature)
        do {
            return try await apiManager.performRawRequest(
                path: path, method: method, headers: headers, body: method == "GET" ? nil : body
            )
        } catch let error as ApiError {
            let errorCode = (error.responseJson?["errorCode"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let message = (error.responseJson?["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? "\(method) \(path) failed with HTTP \(error.statusCode)"
            throw DIError(step: step, message: message, httpCode: error.statusCode, errorCode: errorCode, underlying: error)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DIError(step: step, message: "\(method) \(path) failed: \(error.localizedDescription)", underlying: error)
        }
    }
}
