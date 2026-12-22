import GameController
import SwiftUI

struct BoosteroidPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let player: BoosteroidPlayer
    @State private var confirmEnd = false
    @State private var confirmQueue = false
    @State private var editingQuality = false

    var body: some View {
        ZStack {
            Color.black
            BoosteroidSurface(player: player)
            if player.stage == .playing {
                if player.stats != .off, let format = player.decodedFormat {
                    VStack(alignment: .leading) {
                        Text("\(L10n.text("resolution"))  \(format.width) × \(format.height)")
                        if let fps = player.presentedFPS {
                            Text("\(fps) \(L10n.text("fps"))")
                        }
                        if player.stats == .standard {
                            if let codec = player.activeCodec {
                                Text(codec == .avc ? "AVC" : "HEVC")
                            }
                            if let rate = player.decodedAudioRate {
                                Text("Opus · \(Int(rate / 1000)) kHz · \(L10n.text("stereo"))")
                            }
                            Text("\(L10n.text("max_bitrate"))  \(player.bitrate.label)")
                            if let bps = player.receivedBitsPerSecond {
                                Text("\(L10n.text("bitrate"))  \(Double(bps) / 1_000_000, specifier: "%.1f") Mbps")
                            }
                            if let ping = player.roundTripMilliseconds {
                                Text("\(L10n.text("hud_ping"))  \(ping) ms")
                                    .foregroundStyle(ping > 20 ? Color.yellow : Color.white)
                            }
                            Text(format.metadataDiagnosticSummary)
                        }
                    }
                    .padding().background(.black.opacity(0.7))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
                if player.enteringText {
                    ControllerTextEntryOverlay(instructions: nil, submitText: player.submitText,
                                               onCancel: { player.closeKeyboard(resume: false) },
                                               onAccepted: { player.closeKeyboard(resume: true) }, sendEditingKey: player.sendEditingKey)
                } else if player.overlay, editingQuality {
                    BoosteroidQualityEditor(bitrate: player.bitrate, ceiling: player.mode, size: player.requestedSize, apply: { limit, size in
                        let applied = player.applyQuality(limit, size: size)
                        editingQuality = !applied
                        return applied
                    }, cancel: { editingQuality = false })
                } else if player.overlay {
                    CloudStreamPauseMenu(statsMode: player.stats, onResume: { player.overlay = false },
                                         onCycleStatistics: { player.stats = player.stats.nextHUDLevel }, onLeave: nil,
                                         onEndRequest: { confirmEnd = true }, accessibilityPrefix: "boosteroid", providerActions: {
                                             Button(L10n.text(player.desktopControls ? "remote_gamepad" : "keyboard_and_mouse")) { player.switchInputMode() }
                                             Button(action: player.openKeyboard) {
                                                 if player.desktopControls, let symbol = player.keyboardButtonSymbol {
                                                     Label(L10n.text("controller_text_entry_title"), systemImage: symbol)
                                                 } else {
                                                     Text(L10n.text("controller_text_entry_title"))
                                                 }
                                             }
                                             Button(L10n.text("stream_quality")) { editingQuality = true }
                                                 .accessibilityIdentifier("boosteroid.streamQuality")
                                         }, footer: { EmptyView() })
                }
            } else if let prompt = player.gatewayPrompt {
                VStack(spacing: 28) {
                    Text(L10n.text("boosteroid_alternate_route"))
                        .font(.title2)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 1050)
                    Text(timerInterval: prompt.interval).monospacedDigit()
                    Button(L10n.text("boosteroid_connect_now")) { player.connectAlternate(prompt) }
                        .accessibilityIdentifier("boosteroid.connectAlternate")
                    Button(L10n.text("end_session"), role: .destructive) {
                        Task { await player.endAtGatewayPrompt(prompt) }
                    }
                }
            } else {
                VStack(spacing: 32) {
                    Text(statusLabel).font(.title2)
                    if player.awaitingFirstFrame, let percent = player.startupProgress {
                        ProgressView(value: Double(percent), total: 100) {
                            Text(Double(percent) / 100, format: .percent)
                        }
                        .frame(maxWidth: 480)
                    }
                    if player.stage == .ending, let operation = player.cleanupOperation {
                        Text(verbatim: operation).font(.callout)
                    } else if canReturnToLibrary, player.recoveryTarget == nil {
                        if let detail = player.launchDiagnostic {
                            Text(verbatim: detail).font(.callout)
                        }
                        if let detail = player.endDiagnostic {
                            Text(verbatim: L10n.text("end_session") + " · " + detail).font(.callout)
                        }
                    }
                    if let target = player.recoveryTarget {
                        Text(L10n.format("boosteroid_discovered_session", player.recoveryGameLabel))
                            .multilineTextAlignment(.center)
                        Button(L10n.text(target.action == .end ? "end_session" : "rejoin_session"), role: target.action == .end ? .destructive : nil) {
                            Task { await player.confirmRecoveryTarget(target) }
                        }
                        Button(L10n.text("cancel")) { player.cancelRecoveryTarget() }
                    } else if player.canRejoin {
                        Button(L10n.text("rejoin_session")) { player.rejoin() }
                    }
                    if player.canCancelAccountQueue {
                        Button(L10n.text("cancel_boosteroid_account_queue")) { confirmQueue = true }
                            .confirmationDialog(L10n.text("cancel_boosteroid_account_queue"), isPresented: $confirmQueue, titleVisibility: .visible) {
                                Button(L10n.text("cancel_boosteroid_account_queue"), role: .destructive) { Task { await player.endAccountQueue() } }
                                Button(L10n.text("keep_playing"), role: .cancel) {}
                            }
                    }
                    if player.stage == .rejoining {
                        Button(L10n.text("cancel"), action: player.cancelRejoin)
                    } else if !player.isRestoringRecovery, player.recoveryTarget == nil, player.stage != .ended, player.stage != .ending, player.stage != .failed {
                        Button(player.stage == .cleanupRequired ? L10n.text("end_session") : L10n.text("cancel")) {
                            Task {
                                if player.stage == .cleanupRequired {
                                    await player.endFromRecovery()
                                } else {
                                    await player.end()
                                }
                            }
                        }
                    }
                    if canReturnToLibrary {
                        Button(L10n.text("library")) { player.cancelRecoveryTarget(); dismiss() }
                    }
                }
            }
        }
        .ignoresSafeArea()
        .foregroundStyle(.white)
        .interactiveDismissDisabled()
        .disabled(player.activityPrompt != nil)
        .accessibilityHidden(player.activityPrompt != nil)
        .overlay {
            if let prompt = player.activityPrompt {
                VStack(spacing: 24) {
                    Text(L10n.text("boosteroid_still_playing")).font(.title2)
                    Text(timerInterval: prompt.displayInterval).monospacedDigit()
                    Button(L10n.text("keep_playing")) { player.keepPlaying(prompt) }
                        .accessibilityIdentifier("boosteroid.keepPlaying")
                }
                .padding(60).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
            }
        }
        .onExitCommand {
            if let prompt = player.activityPrompt {
                player.dismissActivity(prompt)
            } else if editingQuality {
                editingQuality = false
            } else if player.stage == .playing {
                player.toggleMenu()
            } else if player.stage == .rejoining {
                player.cancelRejoin()
            } else if player.recoveryTarget != nil {
                player.cancelRecoveryTarget()
            } else if canReturnToLibrary {
                dismiss()
            } else if player.stage != .ending {
                Task { await player.end() }
            }
        }
        .onChange(of: player.stage) {
            _, stage in if stage == .ended {
                dismiss()
            }
        }
        .onChange(of: player.overlay) { _, visible in
            if !visible {
                editingQuality = false
            }
        }
        .onChange(of: scenePhase) { _, phase in
            player.setPresence(visible: phase != .background, focused: phase == .active)
            if phase == .background {
                Task { await player.didEnterBackground() }
            }
        }
        .confirmationDialog(L10n.text("end_session_title"), isPresented: $confirmEnd) {
            Button(L10n.text("end_session"), role: .destructive) { Task { await player.end() } }
            Button(L10n.text("keep_playing"), role: .cancel) {}
        }
    }

    private var canReturnToLibrary: Bool {
        player.isRestoringRecovery || player.stage == .failed || player.stage == .cleanupRequired || player.stage == .ending
    }

    private var statusLabel: String {
        switch player.stage {
        case .allocating: L10n.text("preparing_game")
        case let .queued(position): position.map { L10n.format("in_queue_position", $0) } ?? L10n.text("in_queue")
        case .connecting, .rejoining: L10n.text("connecting_to_session")
        case .failed: L10n.text("stream_failed")
        case .cleanupRequired: L10n.text("session_cleanup_pending")
        case .ending: L10n.text("checking_session_status")
        case .ended, .playing: ""
        }
    }
}

private struct BoosteroidSurface: UIViewControllerRepresentable {
    let player: BoosteroidPlayer

    func makeUIViewController(context _: Context) -> StreamingViewController {
        let controller = StreamingViewController()
        controller.loadViewIfNeeded()
        player.begin(surface: controller.videoSurface)
        return controller
    }

    func updateUIViewController(_ controller: StreamingViewController, context _: Context) {
        controller.controllerUserInteractionEnabled = player.hasLocalControls || player.stage != .playing
        controller.videoSurface.overlayVisible = player.hasLocalControls
    }

    static func dismantleUIViewController(_ controller: StreamingViewController, coordinator _: ()) {
        controller.videoSurface.prepareForDismantle()
    }
}
