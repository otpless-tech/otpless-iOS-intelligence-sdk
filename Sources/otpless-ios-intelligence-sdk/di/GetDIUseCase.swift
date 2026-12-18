import Foundation

/// Server side of the DI check: sends the raw intelligence result to the signed `/sdk/v2/device-fingerprint`.
/// The server can return KILL only for a monitoring trigger (e.g. `FOREGROUND`); an `ON_DEMAND` check
/// (host-app getDI) never kills.
internal final class GetDIUseCase: @unchecked Sendable {

    static let triggerOnDemand = "ON_DEMAND"

    private let repository: DiRepositoryProtocol

    init(repository: DiRepositoryProtocol = DiRepository.shared) {
        self.repository = repository
    }

    func deviceCheck(
        intelligenceData: [String: Any],
        config: DiConfig,
        request: DIRequest,
        trigger: String = GetDIUseCase.triggerOnDemand
    ) async throws -> DIResponse {
        let body = DiRequestBody.deviceCheck(
            data: intelligenceData,
            trigger: trigger,
            configVersion: config.version,
            protectEnabled: config.protectEnabled,
            request: request
        )
        var response = try await withDiRetry { try await repository.deviceCheck(body: body) }
        // The whole response goes to the host app; configVersion falls back to the one the check ran under.
        if response["configVersion"] == nil { response["configVersion"] = config.version }
        return DIResponse(data: response)
    }
}
