#if os(macOS)
import CoreImage
import Testing
@testable import VaultCore
@testable import VaultKeepUI

@Suite struct WiFiCodeTests {
    /// What a camera reads is what was written, also with the longest name and password.
    @Test(arguments: [
        WiFiNetwork(name: #"Nhà; "5G""#, password: #"a\b:c,d;e"#),
        WiFiNetwork(name: String(repeating: ";", count: 32), password: String(repeating: "\\", count: 63)),
    ])
    func theDrawnCodeIsRead(network: WiFiNetwork) throws {
        let image = CIImage(cgImage: try #require(QRCodeView.render(network.text)))
        let page = image.composited(over: CIImage(color: .white).cropped(to: image.extent.insetBy(dx: -40, dy: -40)))
        let reader = try #require(CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
        let codes = reader.features(in: page).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        #expect(codes == [network.text])
    }
}
#endif
