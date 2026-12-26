@testable import CloudNow
import Foundation
import Testing

@Suite("Device-code QR rendering")
struct CloudNowDeviceCodeViewTests {
    @Test("Changing the payload clears the old image and rejects stale completion")
    @MainActor
    func payloadChangeClearsOldImage() {
        var state = QRCodeRenderState<Int>()

        state.begin(payload: "first")
        state.complete(with: 1, payload: "first")
        #expect(state.value == 1)

        state.begin(payload: "second")
        #expect(state.value == nil)

        state.complete(with: 2, payload: "first")
        #expect(state.value == nil)

        state.complete(with: 3, payload: "second")
        #expect(state.value == 3)
    }

    @Test("Clickable URL prefers complete HTTPS verification URL")
    func prefersCompleteVerificationURL() {
        let resolved = CloudNowDeviceCodeView.clickableURL(
            complete: "https://microsoft.com/link?otc=ABCD1234",
            fallback: "microsoft.com/link"
        )

        #expect(resolved == URL(string: "https://microsoft.com/link?otc=ABCD1234"))
    }

    @Test("Clickable URL falls back to schemeless display URL with HTTPS")
    func fallsBackToSchemelessDisplayURL() {
        let resolved = CloudNowDeviceCodeView.clickableURL(
            complete: "",
            fallback: "microsoft.com/link"
        )

        #expect(resolved == URL(string: "https://microsoft.com/link"))
    }

    @Test(
        "Clickable URL rejects non-web schemes and malformed values",
        arguments: [
            ("javascript:alert(1)", "file:///etc/passwd"),
            ("", "not a valid url"),
            ("   ", "   "),
        ]
    )
    func rejectsUnsafeOrMalformedURLs(complete: String, fallback: String) {
        #expect(CloudNowDeviceCodeView.clickableURL(complete: complete, fallback: fallback) == nil)
    }
}
