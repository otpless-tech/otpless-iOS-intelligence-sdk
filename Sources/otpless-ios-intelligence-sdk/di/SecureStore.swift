import Foundation
import OtplessEventIO

/// This SDK's Keychain values, kept per app id (Android keeps them in event-io's encrypted prefs).
internal enum SecureStore {

    enum Keys {
        static let cachedClientId = "otpless_longclaw_client_id"
        static let cachedClientSecret = "otpless_longclaw_client_secret"
        static let diConfig = "otpless_di_config"
        /// Cached `state` added to the v1 intelligence push, as on Android (`Constants.Keys.STATE_KEY`).
        static let state = "otpless_longclaw_state"
    }

    private static let servicePrefix = "di_key_secure_"
    private static let lock = NSLock()
    private static var storage: EventIoSecureStorage?
    private static var storageAppId = ""

    private static func current() -> EventIoSecureStorage {
        let appId = OTPlessIntelligence.shared.merchantAppId
        lock.lock(); defer { lock.unlock() }
        if let storage = storage, storageAppId == appId { return storage }
        let created = EventIoSecureStorage(service: servicePrefix + appId)
        storage = created
        storageAppId = appId
        return created
    }

    /// Value for `key`, or "" if missing or unreadable.
    static func read(_ key: String) -> String { current().getString(forKey: key) }

    static func save(_ key: String, _ value: String) { current().saveString(value, forKey: key) }

    /// Intelligence credential from the last bootstrap, so a later launch can init intelligence at startup.
    static var cachedCredential: (clientId: String, secret: String)? {
        let clientId = read(Keys.cachedClientId)
        let secret = read(Keys.cachedClientSecret)
        return clientId.isEmpty || secret.isEmpty ? nil : (clientId, secret)
    }

    static func saveCredential(clientId: String, secret: String) {
        save(Keys.cachedClientId, clientId)
        save(Keys.cachedClientSecret, secret)
    }
}
