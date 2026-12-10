import Foundation

/// Values injected at build time from `Config.xcconfig` / `Secrets.xcconfig` through Info.plist.
enum AppConfig {
    static var appId: String {
        let value = (Bundle.main.object(forInfoDictionaryKey: "OTPLESS_APP_ID") as? String) ?? ""
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // An unset build setting leaves the literal "$(OTPLESS_APP_ID)" or the template placeholder behind.
        if trimmed.isEmpty || trimmed.hasPrefix("$(") || trimmed == "your_app_id" { return "" }
        return trimmed
    }
}
