import OTPlessIntelligence
import SwiftUI

struct IntelligenceResultCard: View {
    let response: IntelligenceApiResponse
    let time: Date

    /// Same keys the Android sample checks for raised risk flags.
    private static let flagKeys = [
        "rooted", "emulator", "hooking", "cloned", "appTampering", "vpn", "proxy",
        "geoSpoofed", "mirroredScreen", "developerOptionsEnabled", "usbDebugging", "remoteAppProviders",
    ]

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private var data: [String: Any] { response.intelligenceResponse ?? [:] }

    var body: some View {
        Card {
            HStack {
                Text("Intelligence result").font(.headline)
                Spacer()
                Text(Self.timeFormatter.string(from: time)).font(.caption).foregroundColor(.secondary)
            }

            InfoRow(label: "dfrId", value: response.dfrId.isEmpty ? "-" : response.dfrId, monospaced: true)

            if data.isEmpty {
                Text("The server returned only the dfrId; look it up on your backend for the full intelligence.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } else {
                InfoRow(label: "Device risk score", value: string(data["deviceRiskScore"]))
                InfoRow(label: "Session risk score", value: string(data["sessionRiskScore"]))
                InfoRow(label: "Request id", value: string(data["requestId"]), monospaced: true)

                SectionTitle(title: "Risk flags")
                let raised = Self.flagKeys.filter { (data[$0] as? Bool) == true }
                if raised.isEmpty {
                    Text("None raised").font(.footnote).foregroundColor(.secondary)
                } else {
                    FlowPills(items: raised, tone: .bad)
                }

                SectionTitle(title: "Full response")
                CodeBlock(text: prettyJSON(data))
            }
        }
    }

    private func string(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "-" }
        return "\(value)"
    }

    private func prettyJSON(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let json = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: json, encoding: .utf8)
        else { return "\(object)" }
        return text
    }
}
