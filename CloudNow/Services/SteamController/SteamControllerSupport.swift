import Foundation
import Observation
import UIKit

/// The device-level Steam Controller setting. Bluetooth work, and the Bluetooth permission
/// prompt, start only after the user turns it on; the choice persists across launches and
/// applies to both providers.
@Observable
@MainActor
final class SteamControllerSupport {
    static let preferenceKey = "cloudnow.input.steamController.enabled.v1"

    private(set) var isEnabled: Bool

    @ObservationIgnored private let preferences: any PreferencesStore
    @ObservationIgnored private let connector: any SteamControllerConnecting
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var activationObserver: NSObjectProtocol?

    init(
        preferences: any PreferencesStore = UserDefaultsPreferencesStore(),
        connector: any SteamControllerConnecting = SteamControllerBluetoothManager(),
        notificationCenter: NotificationCenter = .default
    ) {
        self.preferences = preferences
        self.connector = connector
        self.notificationCenter = notificationCenter
        isEnabled = preferences.string(forKey: Self.preferenceKey) == "1"
        activationObserver = notificationCenter.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applicationDidBecomeActive()
            }
        }
    }

    isolated deinit {
        if let activationObserver {
            notificationCenter.removeObserver(activationObserver)
        }
    }

    /// Resumes Bluetooth work at launch when support was turned on earlier.
    func activate() {
        guard isEnabled, !isRunning else { return }
        isRunning = true
        connector.start()
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        preferences.setString(enabled ? "1" : "0", forKey: Self.preferenceKey)
        if enabled {
            isRunning = true
            connector.start()
            connector.scanForControllers()
        } else {
            isRunning = false
            connector.stop()
        }
    }

    /// Returning to CloudNow reconnects controllers and, when none is connected, looks for
    /// controllers in pairing mode again.
    private func applicationDidBecomeActive() {
        guard isRunning else { return }
        connector.refresh()
    }
}
