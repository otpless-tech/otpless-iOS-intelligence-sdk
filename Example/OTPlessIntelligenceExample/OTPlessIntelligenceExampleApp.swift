import CoreLocation
import SwiftUI

@main
struct OTPlessIntelligenceExampleApp: App {
    @StateObject private var sdk = SDKState()
    private let locationManager = CLLocationManager()

    var body: some Scene {
        WindowGroup {
            IntelligenceScreen()
                .environmentObject(sdk)
                .onAppear {
                    // Location improves GPS / geo-spoofing signals; the SDK never asks for it itself.
                    if locationManager.authorizationStatus == .notDetermined {
                        locationManager.requestWhenInUseAuthorization()
                    }
                    sdk.initialize()
                }
        }
    }
}
