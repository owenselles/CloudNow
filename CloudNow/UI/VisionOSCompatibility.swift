#if os(visionOS)
    import GameController
    import SwiftUI

    struct VisionOSCardButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .contentShape(
                    .hoverEffect,
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                .hoverEffect(.highlight)
                .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
        }
    }

    extension ButtonStyle where Self == VisionOSCardButtonStyle {
        static var card: VisionOSCardButtonStyle {
            VisionOSCardButtonStyle()
        }
    }

    extension View {
        func focusSection() -> some View {
            self
        }

        @ViewBuilder
        func onExitCommand(perform action: (() -> Void)?) -> some View {
            if let action {
                onKeyPress(.escape) {
                    action()
                    return .handled
                }
            } else {
                self
            }
        }

        func onPlayPauseCommand(perform _: (() -> Void)?) -> some View {
            self
        }

        func capturesVisionOSGamepadEvents(_ isEnabled: Bool) -> some View {
            handlesGameControllerEvents(
                matching: isEnabled ? .gamepad : [],
                withOptions: .receivesEventsInView(false)
            )
        }
    }
#endif
