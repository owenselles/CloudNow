import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

struct CloudNowDeviceCodeView: View {
    let title: String
    let code: String
    let verificationURL: String
    let verificationURLComplete: String
    var accentColor: Color = .green
    var accessibilityIdentifier = "device-code-login"
    var primaryForegroundColor: Color = .white
    var secondaryForegroundColor: Color = .secondary
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 40) {
            Text(title)
                .font(.title.weight(.semibold))
                .foregroundStyle(primaryForegroundColor)
                .accessibilityIdentifier(accessibilityIdentifier)

            qrCodeContent

            VStack(spacing: 12) {
                Text(L10n.text("scan_qr_or_go_to"))
                    .font(.title3)
                    .foregroundStyle(secondaryForegroundColor)
                verificationURLContent
                Text(L10n.text("and_enter_pin"))
                    .font(.title3)
                    .foregroundStyle(secondaryForegroundColor)
            }

            Text(formattedCode)
                .font(.system(size: 72, weight: .bold, design: .monospaced))
                .foregroundStyle(accentColor)
                .tracking(8)
                .accessibilityIdentifier("\(accessibilityIdentifier).code")

            HStack(spacing: 12) {
                ProgressView()
                    .tint(secondaryForegroundColor)
                Text(L10n.text("waiting_for_sign_in"))
                    .font(.body)
                    .foregroundStyle(secondaryForegroundColor)
            }

            Button(L10n.text("cancel"), action: onCancel)
                .buttonStyle(.bordered)
                .tint(.gray)
                .accessibilityIdentifier("\(accessibilityIdentifier).cancel")
        }
        .padding(60)
    }

    @ViewBuilder
    private var qrCodeContent: some View {
        let qr = QRCodeView(payload: verificationURLComplete)
            .frame(width: 280, height: 280)
            .clipShape(.rect(cornerRadius: 16))

        #if os(visionOS)
            if let destinationURL = Self.clickableURL(
                complete: verificationURLComplete,
                fallback: verificationURL
            ) {
                Link(destination: destinationURL) {
                    qr
                        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .hoverEffect(.lift)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("scan_qr_or_go_to"))
                .accessibilityValue(verificationURLComplete)
                .accessibilityIdentifier("\(accessibilityIdentifier).qr")
            } else {
                qr
                    .accessibilityLabel(L10n.text("scan_qr_or_go_to"))
                    .accessibilityValue(verificationURLComplete)
                    .accessibilityIdentifier("\(accessibilityIdentifier).qr")
            }
        #else
            qr
                .accessibilityLabel(L10n.text("scan_qr_or_go_to"))
                .accessibilityValue(verificationURLComplete)
                .accessibilityIdentifier("\(accessibilityIdentifier).qr")
        #endif
    }

    @ViewBuilder
    private var verificationURLContent: some View {
        #if os(visionOS)
            if let destinationURL = Self.clickableURL(
                complete: verificationURLComplete,
                fallback: verificationURL
            ) {
                Link(destination: destinationURL) {
                    HStack(spacing: 12) {
                        Text(verificationURL)
                            .font(.system(size: 32, weight: .semibold, design: .monospaced))
                            .underline()
                        Image(systemName: "arrow.up.right.square")
                            .font(.title2.weight(.semibold))
                    }
                    .foregroundStyle(accentColor)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 6)
                    .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .hoverEffect(.highlight)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("\(accessibilityIdentifier).verification-url")
            } else {
                Text(verificationURL)
                    .font(.system(size: 32, weight: .semibold, design: .monospaced))
                    .foregroundStyle(primaryForegroundColor)
                    .accessibilityIdentifier("\(accessibilityIdentifier).verification-url")
            }
        #else
            Text(verificationURL)
                .font(.system(size: 32, weight: .semibold, design: .monospaced))
                .foregroundStyle(primaryForegroundColor)
                .accessibilityIdentifier("\(accessibilityIdentifier).verification-url")
        #endif
    }

    nonisolated static func clickableURL(complete: String, fallback: String) -> URL? {
        if let completeURL = normalizedWebURL(from: complete) {
            return completeURL
        }
        return normalizedWebURL(from: fallback)
    }

    private nonisolated static func normalizedWebURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else {
            return nil
        }
        if let direct = URL(string: trimmed), let scheme = direct.scheme?.lowercased() {
            guard scheme == "https" || scheme == "http",
                  let host = direct.host,
                  !host.isEmpty
            else {
                return nil
            }
            return direct
        }
        guard !trimmed.contains("://"),
              let withScheme = URL(string: "https://\(trimmed)"),
              let host = withScheme.host,
              !host.isEmpty,
              host.contains(".")
        else {
            return nil
        }
        return withScheme
    }

    private var formattedCode: String {
        guard code.count == 8 else { return code }
        return "\(code.prefix(4)) \u{2014} \(code.suffix(4))"
    }
}

struct QRCodeView: View {
    let payload: String
    @State private var renderState = QRCodeRenderState<Image>()

    var body: some View {
        ZStack {
            Color.white

            if let image = renderState.value {
                image
                    .renderingMode(.original)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .tint(.black)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipped()
        .task(id: payload) {
            renderState.begin(payload: payload)
            let rendered = await QRCodeRenderer.shared.render(payload: payload)
            guard !Task.isCancelled else { return }
            let image = rendered.map {
                Image(decorative: $0.image, scale: 1)
            }
            renderState.complete(with: image, payload: payload)
        }
    }
}

struct QRCodeRenderState<Value> {
    private(set) var value: Value?
    private var activePayload: String?

    init() {}

    mutating func begin(payload: String) {
        activePayload = payload
        value = nil
    }

    mutating func complete(with value: Value?, payload: String) {
        guard payload == activePayload else { return }
        self.value = value
    }
}

private struct SendableCGImage: @unchecked Sendable {
    let image: CGImage
}

private actor QRCodeRenderer {
    static let shared = QRCodeRenderer()
    private var context: CIContext?

    func render(payload: String) -> SendableCGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(
            by: CGAffineTransform(scaleX: 10, y: 10)
        )
        let context: CIContext
        if let cachedContext = self.context {
            context = cachedContext
        } else {
            let newContext = CIContext(options: [
                .useSoftwareRenderer: true,
            ])
            self.context = newContext
            context = newContext
        }
        guard let cgImage = context.createCGImage(
            scaled,
            from: scaled.extent,
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        ) else {
            return nil
        }
        return SendableCGImage(image: cgImage)
    }
}
