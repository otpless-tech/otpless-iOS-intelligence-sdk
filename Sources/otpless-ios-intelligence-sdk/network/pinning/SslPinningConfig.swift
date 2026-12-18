import Foundation
import OtplessEventIO

/// SSL pinning material shipped with this SDK release, shared by every pinned client in the SDK.
internal enum SslPinningConfig {

    private static let manifestUrl = "https://d3efyv4lemhheo.cloudfront.net/envelope.json"

    static let credential = SslPinningCredential(
        manifestUrl: manifestUrl,
        saltHex: OtplessVaultConstant.saltHex,
        verifyAnchorsHex: OtplessVaultConstant.verifyAnchorsHex,
        baselinePinsHex: OtplessVaultConstant.baselinePinsHex
    )

    /// Pinning for `ApiManager.PLATFORM_BASE_URL`; other hosts are not pinned.
    static var platformPinning: EventIoSslPinning? {
        EventIoSslPinningFactory.instance(baseUrl: ApiManager.PLATFORM_BASE_URL, credential: credential)
    }
}

/// saltHex and verifyAnchorsHex are copied from the Android SDK's generated `OtplessVaultConstant.kt` (same KMS
/// anchors). Regenerate there with `./gradlew :veritaserum-impl:refreshKeyVault` and copy the values here.
///
/// saltHex is 16 bytes XORed into the blobs cycling by (i mod 16). verifyAnchorsHex decodes to newline-separated
/// base64 SPKI keys; baselinePinsHex decodes to `host\tpin\tpin…\n` lines, one per host:
/// - signature.otpless.app: Android's pins (the *.otpless.app leaf key and a backup key).
/// - platform.otpless.tech (`ApiManager.PLATFORM_BASE_URL`): added here by hand until the backend publishes pins
///   for it: the otpless.tech leaf key, Amazon RSA 2048 M01 and Amazon Root CA 1. A match on any certificate in
///   the chain passes, so the CA pins keep working when AWS renews the leaf with a new key.
internal enum OtplessVaultConstant {
    static let saltHex = "9F3AC18D7E42B5601FE7248BD936A471"
    static let verifyAnchorsHex = "D27CAAFA3B35EC2854887EC2A35C9432DE6B98C4352DEF29658D14CF9867C735CE5D80C83A35D03258844CFBB704C649C958A4BC3808DF572F8D65E1A302EE32EB0BEAC8133AE3514EA066C3B1469202D20EA0BE273384562CBE65DBAD459418EA7BA5E34731C43477B312E3BA19ED3CD64FA8F52634FE524A8019B6D37BE21AE87FB6D43609DA3A569D4EBB9A77F528D671AED73738DF505BA675E89D67C330DA7588F54C1AF60866C86DFAE140F11FF50F8CBF172D80186AC86DB9B85EF639DE088FC12A11FB167AB145E6AD50E133CB7DA6EE110DFE045C846ACAB3058B1EF06BBBE82E2DEC2D59A40FA4EF07FC3BDD6C88E31F18D25D22ED"
    static let baselinePinsHex = "EC53A6E31F36C0127AC94BFFA95AC102EC14A0FD0E4BC6087ED511BDF664D545AD09F0C74925EF0F51B073CEEB75EC00E54396F80A18DE52529E0FE68A709046EF4D99E64B26D41722EE57E3B8049147B068F1DC0611820F66B162D39B57F414E66287BE3318FC27468E68FE9000FC00E67C8CC30E378D3A459D4FB3E43CD41DFE4EA7E20C2F9B0F6B9748EEAA458A05FA59A9840D2AD4522AD10BD3BF47E144DA08B6DD5131823A26864CDB9E5CF208C90AF1D43034FD222ECC4AB9B17CD41CCD728FCE1D1388696C8F45B9EC008B35E772F5F90A76852C348240FE9F00D70BEF63F7D9310CD91877BD4CC9BD1DD43BA64DA3C5121387066A901982AA5EC543AA0CEEA6550FF7075BAF11DC9E40E848DD59AFB83C2786507CB547C7E950913EB474B8E22637E2144E837CBAB87F997B"
}
