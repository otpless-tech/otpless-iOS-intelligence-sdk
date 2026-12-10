import OTPlessIntelligence
import SwiftUI

struct IntelligenceScreen: View {
    @EnvironmentObject private var sdk: SDKState

    @State private var isLoading = false
    @State private var result: Result<IntelligenceApiResponse, Error>?
    @State private var resultTime = Date()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                ScreenHeader(
                    title: "Intelligence",
                    subtitle: "Collect device intelligence and push it to OTPless"
                )

                sdkStatus

                ActionButton(
                    title: "Get intelligence",
                    isLoading: isLoading,
                    action: fetch
                )

                switch result {
                case .none:
                    EmptyHint(text: "Tap the button to collect intelligence.")
                case .success(let response):
                    IntelligenceResultCard(response: response, time: resultTime)
                case .failure(let error):
                    ErrorCard(title: "Intelligence failed", message: describe(error))
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
    }

    @ViewBuilder
    private var sdkStatus: some View {
        HStack(spacing: 8) {
            Text("SDK").font(.footnote).foregroundColor(.secondary)
            switch sdk.status {
            case .idle, .initializing:
                Pill(text: "Initializing…")
            case .ready:
                Pill(text: "Ready", tone: .good)
            case .failed:
                Pill(text: "Init failed", tone: .bad)
                Button("Retry") { sdk.initialize() }.font(.footnote)
            case .missingAppId:
                Pill(text: "Set OTPLESS_APP_ID in Example/Secrets.xcconfig", tone: .warn)
            }
            Spacer(minLength: 0)
        }
    }

    private func fetch() {
        // Like the Android sample, the button is always tappable and problems show up in the error card.
        if sdk.status == .missingAppId {
            result = .failure(ExampleError.missingAppId)
            resultTime = Date()
            return
        }
        if sdk.status == .failed { sdk.initialize() }

        isLoading = true
        Task {
            // Same sample values as the Android example app.
            let millis = Int64(Date().timeIntervalSince1970 * 1000)
            let params = ["rsId": "rsId_\(UUID().uuidString)-\(millis)"]
            let updateInfo = UpdateInfo(
                phoneNumber: "unknown",
                merchantId: "unknown",
                phoneInputType: .manual,
                userEventType: .transaction,
                additionalInput: params
            )
            let outcome: Result<IntelligenceApiResponse, Error>
            do {
                outcome = .success(
                    try await OTPlessIntelligence.shared.fetchIntelligence(params: params, updateInfo: updateInfo)
                )
            } catch {
                outcome = .failure(error)
            }
            await MainActor.run {
                result = outcome
                resultTime = Date()
                isLoading = false
            }
        }
    }

    private func describe(_ error: Error) -> String {
        if let error = error as? ExampleError { return error.message }
        guard let error = error as? OTPlessIntelligenceError else {
            return error.localizedDescription
        }
        switch error {
        case .notConfigured:
            switch sdk.status {
            case .idle, .initializing:
                return "SDK not initialised yet — initialisation is still running. Try again in a moment."
            case .failed:
                return "SDK not initialised — initialisation failed (check the app id and network). Retrying init now."
            default:
                return "SDK not initialised"
            }
        case .intelligenceError(let requestId, let message):
            return requestId.isEmpty ? message : "\(message)\nrequestId: \(requestId)"
        case .unknown:
            return "Unknown intelligence error"
        }
    }
}

private enum ExampleError: Error {
    case missingAppId

    var message: String {
        switch self {
        case .missingAppId:
            return "No app id configured. Copy Example/Secrets.example.xcconfig to Example/Secrets.xcconfig, set OTPLESS_APP_ID, then rebuild."
        }
    }
}
