import Foundation
@preconcurrency import GameController

/// Receives rumble for a controller that GameController cannot drive with Core Haptics.
nonisolated protocol ControllerRumbleOutput: AnyObject, Sendable {
    /// Magnitudes use the XInput 0...65535 scale. Zero for both stops the motors.
    func setRumble(lowFrequency: UInt16, highFrequency: UInt16)
}

extension Notification.Name {
    /// Posted on the main thread with the bridged `GCController` as the object.
    nonisolated static let cloudNowControllerDidConnect = Notification.Name("CloudNowControllerDidConnect")
    /// Posted on the main thread with the bridged `GCController` as the object.
    nonisolated static let cloudNowControllerDidDisconnect = Notification.Name("CloudNowControllerDidDisconnect")
}

/// Tracks controllers that CloudNow connects itself, outside GameController discovery.
final nonisolated class BridgedControllerRegistry: @unchecked Sendable {
    static let shared = BridgedControllerRegistry()

    private struct Entry {
        let controller: GCController
        let rumbleOutput: (any ControllerRumbleOutput)?
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let notificationCenter: NotificationCenter

    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
    }

    var controllers: [GCController] {
        lock.lock()
        defer { lock.unlock() }
        return entries.map(\.controller)
    }

    func rumbleOutput(for controller: GCController) -> (any ControllerRumbleOutput)? {
        lock.lock()
        defer { lock.unlock() }
        return entries.first { $0.controller === controller }?.rumbleOutput
    }

    func contains(_ controller: GCController) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries.contains { $0.controller === controller }
    }

    /// Adds a controller and posts `cloudNowControllerDidConnect` on the main queue.
    func register(_ controller: GCController, rumbleOutput: (any ControllerRumbleOutput)?) {
        lock.lock()
        let isNew = !entries.contains { $0.controller === controller }
        if isNew {
            entries.append(Entry(controller: controller, rumbleOutput: rumbleOutput))
        }
        lock.unlock()

        if isNew {
            post(.cloudNowControllerDidConnect, controller: controller)
        }
    }

    /// Removes a controller and posts `cloudNowControllerDidDisconnect` on the main queue.
    func unregister(_ controller: GCController) {
        lock.lock()
        let countBefore = entries.count
        entries.removeAll { $0.controller === controller }
        let removed = entries.count != countBefore
        lock.unlock()

        if removed {
            post(.cloudNowControllerDidDisconnect, controller: controller)
        }
    }

    /// GameController posts connection notifications on the main thread, and observers rely on
    /// it. Posting asynchronously on the main queue keeps connect and disconnect in call order.
    private func post(_ name: Notification.Name, controller: GCController) {
        // GCController is not Sendable; NotificationCenter only hands the object to observers.
        nonisolated(unsafe) let controller = controller
        let center = notificationCenter
        DispatchQueue.main.async {
            center.post(name: name, object: controller)
        }
    }
}

/// Every controller CloudNow can read: those GameController discovers plus controllers that
/// CloudNow bridges itself, such as Steam Controllers over Bluetooth LE. Input drivers and
/// device observers use this instead of `GCController.controllers()` and observe both
/// notification sets so bridged controllers behave like system controllers.
nonisolated enum GameControllerDirectory {
    static let didConnectNotifications: [Notification.Name] = [
        .GCControllerDidConnect,
        .cloudNowControllerDidConnect,
    ]

    static let didDisconnectNotifications: [Notification.Name] = [
        .GCControllerDidDisconnect,
        .cloudNowControllerDidDisconnect,
    ]

    static func controllers(
        registry: BridgedControllerRegistry = .shared
    ) -> [GCController] {
        GCController.controllers() + registry.controllers
    }

    static func rumbleOutput(
        for controller: GCController,
        registry: BridgedControllerRegistry = .shared
    ) -> (any ControllerRumbleOutput)? {
        registry.rumbleOutput(for: controller)
    }

    static func isBridged(
        _ controller: GCController,
        registry: BridgedControllerRegistry = .shared
    ) -> Bool {
        registry.contains(controller)
    }

    static func bridgedControllers(
        registry: BridgedControllerRegistry = .shared
    ) -> [GCController] {
        registry.controllers
    }
}
