import Foundation
import OTPlessIntelligence

/// Tracks the SDK's initialisation, which on iOS is asynchronous and reports back through a completion.
@MainActor
final class SDKState: ObservableObject {
    enum Status: Equatable {
        case idle
        case missingAppId
        case initializing
        case ready
        case failed
    }

    @Published private(set) var status: Status = .idle

    func initialize() {
        guard status == .idle || status == .failed else { return }

        let appId = AppConfig.appId
        guard !appId.isEmpty else {
            status = .missingAppId
            return
        }

        status = .initializing
        OTPlessIntelligence.shared.initialize(appId: appId) { success in
            Task { @MainActor [weak self] in
                self?.status = success ? .ready : .failed
            }
        }
    }
}
