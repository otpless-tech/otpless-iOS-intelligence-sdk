import Foundation
import OtplessEventIO

/// Builds the full header set for a signed `/di/...` or `/sdk/v2/...` call. Pure, so it is unit-tested.
internal enum DiSigning {
    static let headerAppId = "appId"
    /// `IOS_APP_ATTEST` (App Attest assertion) or `IOS_ECDSA` (Secure Enclave signature), from the signature itself;
    /// Android sends ANDROID_ECDSA.
    static let headerScheme = "X-OTPL-Scheme"

    // Signed paths: leading slash, no host, no query (they go into the canonical bytes as-is).
    static let pathBootstrap = "/di/bootstrap"
    static let pathConfig = "/di/config"
    static let pathDeviceCheck = "/sdk/v2/device-fingerprint"

    static func headers(appId: String, signature: SignatureHeaders) -> [String: String] {
        var headers = signature.toDictionary()
        headers[headerAppId] = appId
        headers[headerScheme] = signature.scheme
        return headers
    }
}

/// Registers this install's device key with the attestation backend through event-io's `DeviceKeyService`.
internal enum DeviceKeyManager {

    static let challengePath = "attestation/v1/challenge"
    static let registerPath = "attestation/v1/register"

    static func service() -> DeviceKeyService {
        DeviceKeyService.instance(config: DeviceKeyConfig(
            appId: OTPlessIntelligence.shared.merchantAppId,
            baseUrl: ApiManager.PLATFORM_BASE_URL,
            challengePath: challengePath,
            registerPath: registerPath,
            sslCredential: SslPinningConfig.credential,
            pinningEnabled: true
        ))
    }

    @discardableResult
    static func register() async throws -> DeviceKeyInfo {
        do {
            let info = try await service().register()
            OTPlessLogger.log("device key registered: \(info.keyId) (\(info.securityLevel.rawValue))")
            return info
        } catch {
            OTPlessLogger.log("device key registration failed: \(error.localizedDescription)", level: .error)
            throw error
        }
    }
}
