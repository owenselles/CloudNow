import SwiftUI

struct GameStoreView: View {
    let gameTitle: String
    let storeName: String
    let url: URL

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 28) {
            Text(L10n.format("view_in_store", storeName))
                .font(.title.weight(.semibold))
            Text(gameTitle)
                .font(.title3)
                .multilineTextAlignment(.center)
            qrCodeContent
            Text(L10n.text("game_store_phone_description"))
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 1100)
            storeURLContent
            Button(L10n.text("close")) {
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("game-store-qr.close")
        }
        .padding(60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("game-store-qr")
        .onExitCommand {
            dismiss()
        }
        .blocksGlobalControllerNavigation()
    }

    @ViewBuilder
    private var qrCodeContent: some View {
        let qr = QRCodeView(payload: url.absoluteString)
            .frame(width: 280, height: 280)
            .clipShape(.rect(cornerRadius: 16))

        #if os(visionOS)
            Link(destination: url) {
                qr
                    .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .hoverEffect(.lift)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text("scan_qr_or_go_to"))
            .accessibilityValue(url.absoluteString)
            .accessibilityIdentifier("game-store-qr.code")
        #else
            qr
                .accessibilityLabel(L10n.text("scan_qr_or_go_to"))
                .accessibilityValue(url.absoluteString)
                .accessibilityIdentifier("game-store-qr.code")
        #endif
    }

    @ViewBuilder
    private var storeURLContent: some View {
        #if os(visionOS)
            Link(destination: url) {
                HStack(spacing: 10) {
                    Text(url.absoluteString)
                        .font(.callout.monospaced())
                        .underline()
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                    Image(systemName: "arrow.up.right.square")
                        .font(.callout.weight(.semibold))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 12, style: .continuous))
                .hoverEffect(.highlight)
            }
            .buttonStyle(.plain)
        #else
            Text(url.absoluteString)
                .font(.callout.monospaced())
                .multilineTextAlignment(.center)
                .lineLimit(3)
        #endif
    }
}
