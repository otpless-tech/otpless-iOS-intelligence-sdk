import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// A change to apply to the intelligence SDK through `OTPlessIntelligence.updateIntelligenceState(_:)`
/// (Android `IntelligenceState`).
///
/// iOS supports user info and screen capture protection. Android's behaviour analysis and capture context have no
/// equivalent in the iOS intelligence SDK.
public enum IntelligenceState {
    /// User and session info (`UpdateInfo`) applied to the intelligence SDK's options.
    case info(UpdateInfo)
    #if canImport(UIKit)
    /// Blocks (`startCapture` true) or allows again screenshots and screen recording on `viewController`.
    case screenProtection(startCapture: Bool, viewController: UIViewController)
    #endif
}
