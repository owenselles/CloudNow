@testable import CloudNow
import Foundation
@preconcurrency import GameController
import Testing
import UIKit

@Suite("Steam Controller")
struct SteamControllerTests {
    @Suite("Input reports")
    struct InputReports {
        @Test("Buttons, triggers, and sticks decode from the shared report fields")
        func decodesGamepadFields() throws {
            let state = try #require(SteamControllerReportParser.state(from: SteamReportFixture.report(
                buttons: [.a, .rightShoulder, .menu, .view, .steam, .dpadUp, .leftStickClick],
                leftTrigger: 32767,
                rightTrigger: 16384,
                leftStick: (32767, -32768),
                rightStick: (0, 16384)
            )))

            #expect(state.buttons == [.a, .rightShoulder, .menu, .view, .steam, .dpadUp, .leftStickClick])
            #expect(state.leftTrigger == 1)
            #expect(abs(state.rightTrigger - 0.5) < 0.001)
            #expect(state.leftStick == SteamControllerStick(x: 1, y: -1))
            #expect(state.rightStick.x == 0)
            #expect(abs(state.rightStick.y - 0.5) < 0.001)
        }

        @Test("Button bits match SDL's report layout")
        func buttonBits() {
            #expect(SteamControllerButtons.a.rawValue == 0x0000_0001)
            #expect(SteamControllerButtons.menu.rawValue == 0x0000_0040)
            #expect(SteamControllerButtons.view.rawValue == 0x0000_4000)
            #expect(SteamControllerButtons.steam.rawValue == 0x0001_0000)
            #expect(SteamControllerButtons.leftShoulder.rawValue == 0x0008_0000)
            #expect(SteamControllerButtons.rightShoulder.rawValue == 0x0000_0200)
        }

        @Test("Negative trigger readings clamp to released")
        func triggerClamp() throws {
            let state = try #require(SteamControllerReportParser.state(
                from: SteamReportFixture.report(leftTrigger: -200)
            ))
            #expect(state.leftTrigger == 0)
        }

        @Test("Reports shorter than the gamepad fields are rejected")
        func shortReport() {
            let report = SteamReportFixture.report().prefix(SteamControllerReportParser.minimumLength - 1)
            #expect(SteamControllerReportParser.state(from: Data(report)) == nil)
        }

        @Test("Reports that end after the gamepad fields still decode")
        func truncatedReport() throws {
            let report = SteamReportFixture.report(buttons: [.y], rightTrigger: 32767)
                .prefix(SteamControllerReportParser.minimumLength)
            let state = try #require(SteamControllerReportParser.state(from: Data(report)))
            #expect(state.buttons == [.y])
            #expect(state.rightTrigger == 1)
        }

        @Test("Parsing works on a data slice with a nonzero start index")
        func dataSlice() throws {
            var data = Data([0xFF, 0xFF])
            data.append(SteamReportFixture.report(buttons: [.b]))
            let slice = data.dropFirst(2)
            let state = try #require(SteamControllerReportParser.state(from: slice))
            #expect(state.buttons == [.b])
        }
    }

    @Suite("Commands")
    struct Commands {
        @Test("Lizard mode is turned off with one settings message")
        func lizardModeOff() {
            let command = SteamControllerCommand.disableLizardMode()
            #expect(command.count == 64)
            #expect(Array(command.prefix(5)) == [0x87, 0x03, 0x09, 0x00, 0x00])
            #expect(command.dropFirst(5).allSatisfy { $0 == 0 })
        }

        @Test("Rumble writes little-endian motor speeds without the report ID")
        func rumble() {
            let command = SteamControllerCommand.rumble(lowFrequency: 0x1234, highFrequency: 0xABCD)
            #expect(Array(command) == [0x00, 0x00, 0x00, 0x34, 0x12, 0x00, 0xCD, 0xAB, 0x00])
        }
    }

    @Suite("Gamepad bridge")
    struct GamepadBridge {
        @Test("Reports update the snapshot gamepad and call the profile handler once")
        func appliesState() throws {
            let queue = DispatchQueue(label: "SteamControllerTests.bridge")
            let bridge = SteamControllerGamepadBridge()
            bridge.controller.handlerQueue = queue
            let gamepad = try #require(bridge.controller.extendedGamepad)
            let calls = HandlerCounter()
            gamepad.valueChangedHandler = { _, _ in calls.increment() }

            bridge.apply(SteamControllerState(
                buttons: [.a, .menu, .view, .steam, .dpadLeft, .rightStickClick],
                leftTrigger: 0.25,
                rightTrigger: 1,
                leftStick: SteamControllerStick(x: -0.5, y: 0.75),
                rightStick: .centered
            ))
            queue.sync {}

            #expect(calls.value == 1)
            #expect(gamepad.buttonA.isPressed)
            #expect(!gamepad.buttonB.isPressed)
            #expect(gamepad.buttonMenu.isPressed)
            #expect(gamepad.buttonOptions?.isPressed == true)
            // tvOS snapshot gamepads expose no Home button; other platforms do.
            if let home = gamepad.buttonHome {
                #expect(home.isPressed)
            }
            #expect(gamepad.rightThumbstickButton?.isPressed == true)
            #expect(gamepad.dpad.left.isPressed)
            #expect(!gamepad.dpad.right.isPressed)
            #expect(gamepad.leftTrigger.value == 0.25)
            #expect(gamepad.rightTrigger.value == 1)
            #expect(gamepad.leftThumbstick.xAxis.value == -0.5)
            #expect(gamepad.leftThumbstick.yAxis.value == 0.75)
        }

        @Test("A repeated report does not call the profile handler again")
        func unchangedState() {
            let queue = DispatchQueue(label: "SteamControllerTests.unchanged")
            let bridge = SteamControllerGamepadBridge()
            bridge.controller.handlerQueue = queue
            let calls = HandlerCounter()
            bridge.controller.extendedGamepad?.valueChangedHandler = { _, _ in calls.increment() }
            var state = SteamControllerState.neutral
            state.buttons = [.a]
            state.leftStick = SteamControllerStick(x: 0.5, y: 0)

            bridge.apply(state)
            queue.sync {}
            bridge.apply(state)
            queue.sync {}

            #expect(calls.value == 1)
        }

        @Test("A delivery queued before a driver attaches runs on the driver's queue")
        func followsHandlerQueueChange() throws {
            let initialQueue = DispatchQueue(label: "SteamControllerTests.initial")
            let driverQueue = DispatchQueue(label: "SteamControllerTests.driver")
            let driverKey = DispatchSpecificKey<Bool>()
            driverQueue.setSpecific(key: driverKey, value: true)
            let bridge = SteamControllerGamepadBridge()
            bridge.controller.handlerQueue = initialQueue
            let gamepad = try #require(bridge.controller.extendedGamepad)
            let onDriverQueue = HandlerCounter()
            let elsewhere = HandlerCounter()

            let blocker = DispatchSemaphore(value: 0)
            initialQueue.async { blocker.wait() }
            var state = SteamControllerState.neutral
            state.buttons = [.b]
            bridge.apply(state)

            // The driver takes over the controller while the first delivery is still queued.
            driverQueue.sync {
                bridge.controller.handlerQueue = driverQueue
                gamepad.valueChangedHandler = { _, _ in
                    if DispatchQueue.getSpecific(key: driverKey) == true {
                        onDriverQueue.increment()
                    } else {
                        elsewhere.increment()
                    }
                }
            }
            blocker.signal()
            initialQueue.sync {}
            driverQueue.sync {}

            #expect(onDriverQueue.value == 1)
            #expect(elsewhere.value == 0)
            #expect(gamepad.buttonB.isPressed)
        }

        @Test("Reports queued behind a busy handler queue collapse to the newest state")
        func coalescesReports() throws {
            let queue = DispatchQueue(label: "SteamControllerTests.coalesce")
            let bridge = SteamControllerGamepadBridge()
            bridge.controller.handlerQueue = queue
            let gamepad = try #require(bridge.controller.extendedGamepad)
            let calls = HandlerCounter()
            gamepad.valueChangedHandler = { _, _ in calls.increment() }

            queue.sync {
                var pressed = SteamControllerState.neutral
                pressed.buttons = [.x]
                bridge.apply(pressed)
                pressed.buttons = [.y]
                bridge.apply(pressed)
            }
            queue.sync {}

            #expect(calls.value == 1)
            #expect(!gamepad.buttonX.isPressed)
            #expect(gamepad.buttonY.isPressed)
        }

        @Test("Element handlers run on the controller's handler queue")
        func elementHandlersUseHandlerQueue() async throws {
            let queue = DispatchQueue(label: "SteamControllerTests.elements")
            let key = DispatchSpecificKey<Bool>()
            queue.setSpecific(key: key, value: true)
            let bridge = SteamControllerGamepadBridge()
            bridge.controller.handlerQueue = queue
            let gamepad = try #require(bridge.controller.extendedGamepad)
            let observed = HandlerCounter()
            gamepad.buttonB.pressedChangedHandler = { _, _, pressed in
                if pressed, DispatchQueue.getSpecific(key: key) == true {
                    observed.increment()
                }
            }

            var state = SteamControllerState.neutral
            state.buttons = [.b]
            bridge.apply(state)
            // First the bridge delivery, then the element handler GameController queues behind it.
            queue.sync {}
            queue.sync {}

            try await waitUntil { observed.value == 1 }
        }
    }

    @Suite("Bridged controller registry")
    struct Registry {
        @Test("Registered controllers join the directory and post connection notifications")
        func registerAndUnregister() async throws {
            let center = NotificationCenter()
            let registry = BridgedControllerRegistry(notificationCenter: center)
            let controller = GCController.withExtendedGamepad()
            let rumble = RecordingRumbleOutput()
            let events = NotificationRecorder(
                center: center,
                names: [.cloudNowControllerDidConnect, .cloudNowControllerDidDisconnect]
            )

            registry.register(controller, rumbleOutput: rumble)
            registry.register(controller, rumbleOutput: rumble)

            #expect(GameControllerDirectory.controllers(registry: registry).contains { $0 === controller })
            #expect(GameControllerDirectory.isBridged(controller, registry: registry))
            #expect(GameControllerDirectory.rumbleOutput(for: controller, registry: registry) === rumble)
            try await waitUntil { events.records.count == 1 }

            registry.unregister(controller)
            registry.unregister(controller)

            #expect(!GameControllerDirectory.controllers(registry: registry).contains { $0 === controller })
            #expect(!GameControllerDirectory.isBridged(controller, registry: registry))
            #expect(GameControllerDirectory.rumbleOutput(for: controller, registry: registry) == nil)
            try await waitUntil { events.records.count == 2 }
            #expect(events.records.map(\.name) == [.cloudNowControllerDidConnect, .cloudNowControllerDidDisconnect])
            #expect(events.records.allSatisfy { $0.objectID == ObjectIdentifier(controller) })
        }

        @Test("Changes from the Bluetooth queue post on the main thread in order")
        func backgroundChangesPostOnMain() async throws {
            let center = NotificationCenter()
            let registry = BridgedControllerRegistry(notificationCenter: center)
            let controller = GCController.withExtendedGamepad()
            let events = NotificationRecorder(
                center: center,
                names: [.cloudNowControllerDidConnect, .cloudNowControllerDidDisconnect]
            )

            DispatchQueue(label: "SteamControllerTests.bluetooth").sync {
                registry.register(controller, rumbleOutput: nil)
                registry.unregister(controller)
            }

            try await waitUntil { events.records.count == 2 }
            #expect(events.records.map(\.name) == [.cloudNowControllerDidConnect, .cloudNowControllerDidDisconnect])
            let postedOnMainThread = events.records.allSatisfy(\.isMainThread)
            #expect(postedOnMainThread)
        }

        @Test("Directory notification lists include system and bridged names")
        func notificationNames() {
            #expect(GameControllerDirectory.didConnectNotifications == [
                .GCControllerDidConnect,
                .cloudNowControllerDidConnect,
            ])
            #expect(GameControllerDirectory.didDisconnectNotifications == [
                .GCControllerDidDisconnect,
                .cloudNowControllerDidDisconnect,
            ])
        }
    }

    @Suite("Rumble")
    struct Rumble {
        @Test("Controller haptics forward scaled rumble to a bridged controller")
        func forwardsScaledRumble() async throws {
            let registry = BridgedControllerRegistry(notificationCenter: NotificationCenter())
            let controller = GCController.withExtendedGamepad()
            let rumble = RecordingRumbleOutput()
            registry.register(controller, rumbleOutput: rumble)
            let haptics = try #require(ControllerHaptics(controller: controller, registry: registry))

            haptics.setIntensityScale(1.5)
            haptics.setMotors(strong: 1000, weak: 2000)
            haptics.stop()

            try await waitUntil { rumble.values.count == 2 }
            #expect(rumble.values.first == RumbleValue(low: 1500, high: 3000))
            #expect(rumble.values.last == RumbleValue(low: 0, high: 0))
        }

        @Test("Rumble Power scaling clamps to the XInput range")
        func scaling() {
            #expect(ControllerHaptics.scaledMagnitude(60000, scale: 2) == UInt16.max)
            #expect(ControllerHaptics.scaledMagnitude(1000, scale: 0.5) == 500)
            #expect(ControllerHaptics.scaledMagnitude(0, scale: 2) == 0)
            #expect(ControllerHaptics.scaledMagnitude(1000, scale: 0) == 0)
        }

        @Test("Controllers without haptics or a bridged output have no rumble")
        func noRumbleOutput() {
            let registry = BridgedControllerRegistry(notificationCenter: NotificationCenter())
            #expect(ControllerHaptics(controller: GCController.withExtendedGamepad(), registry: registry) == nil)
        }
    }

    @Suite("Setting")
    @MainActor
    struct Setting {
        @Test("Support stays off until the user turns it on, then persists")
        func persistsChoice() throws {
            let suiteName = "SteamControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let preferences = UserDefaultsPreferencesStore(defaults: defaults)
            let connector = RecordingConnector()

            let support = SteamControllerSupport(preferences: preferences, connector: connector)
            support.activate()
            #expect(!support.isEnabled)
            #expect(connector.events.isEmpty)

            support.setEnabled(true)
            #expect(support.isEnabled)
            #expect(connector.events == [.start, .scan])

            let relaunched = RecordingConnector()
            let restored = SteamControllerSupport(preferences: preferences, connector: relaunched)
            restored.activate()
            restored.activate()
            #expect(restored.isEnabled)
            #expect(relaunched.events == [.start])

            restored.setEnabled(false)
            #expect(relaunched.events == [.start, .stop])
            #expect(!SteamControllerSupport(preferences: preferences, connector: RecordingConnector()).isEnabled)
        }

        @Test("Returning to the app refreshes controllers only while support runs")
        func refreshesOnActivation() async throws {
            let suiteName = "SteamControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let center = NotificationCenter()
            let connector = RecordingConnector()
            let support = SteamControllerSupport(
                preferences: UserDefaultsPreferencesStore(defaults: defaults),
                connector: connector,
                notificationCenter: center
            )

            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            try await Task.sleep(for: .milliseconds(50))
            #expect(connector.events.isEmpty)

            support.setEnabled(true)
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            try await waitUntil { connector.events.count == 3 }
            #expect(connector.events == [.start, .scan, .refresh])

            support.setEnabled(false)
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            try await Task.sleep(for: .milliseconds(50))
            #expect(connector.events == [.start, .scan, .refresh, .stop])
        }
    }
}

// MARK: - Fixtures

private enum SteamReportFixture {
    static func report(
        buttons: SteamControllerButtons = [],
        leftTrigger: Int16 = 0,
        rightTrigger: Int16 = 0,
        leftStick: (Int16, Int16) = (0, 0),
        rightStick: (Int16, Int16) = (0, 0)
    ) -> Data {
        var bytes = [UInt8](repeating: 0, count: SteamControllerReportParser.reportLength)
        bytes[0] = 7 // sequence number

        func put(_ value: UInt32, at offset: Int) {
            for index in 0 ..< 4 {
                bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index))
            }
        }

        func put(_ value: Int16, at offset: Int) {
            let raw = UInt16(bitPattern: value)
            bytes[offset] = UInt8(truncatingIfNeeded: raw)
            bytes[offset + 1] = UInt8(truncatingIfNeeded: raw >> 8)
        }

        put(buttons.rawValue, at: 1)
        put(leftTrigger, at: 5)
        put(rightTrigger, at: 7)
        put(leftStick.0, at: 9)
        put(leftStick.1, at: 11)
        put(rightStick.0, at: 13)
        put(rightStick.1, at: 15)
        // Trackpad and motion fields carry data the parser must ignore.
        for offset in 17 ..< bytes.count {
            bytes[offset] = 0xA5
        }
        return Data(bytes)
    }
}

private final class HandlerCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private struct RumbleValue: Equatable {
    let low: UInt16
    let high: UInt16
}

private final class RecordingRumbleOutput: ControllerRumbleOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [RumbleValue] = []

    var values: [RumbleValue] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func setRumble(lowFrequency: UInt16, highFrequency: UInt16) {
        lock.lock()
        recorded.append(RumbleValue(low: lowFrequency, high: highFrequency))
        lock.unlock()
    }
}

private final class RecordingConnector: SteamControllerConnecting, @unchecked Sendable {
    enum Event: Equatable {
        case start
        case stop
        case scan
        case refresh
    }

    private let lock = NSLock()
    private var recorded: [Event] = []

    var events: [Event] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func start() {
        record(.start)
    }

    func stop() {
        record(.stop)
    }

    func scanForControllers() {
        record(.scan)
    }

    func refresh() {
        record(.refresh)
    }

    private func record(_ event: Event) {
        lock.lock()
        recorded.append(event)
        lock.unlock()
    }
}

private struct NotificationRecord: Sendable {
    let name: Notification.Name
    let objectID: ObjectIdentifier?
    let isMainThread: Bool
}

private final class NotificationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [NotificationRecord] = []
    private var tokens: [NSObjectProtocol] = []

    var records: [NotificationRecord] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    init(center: NotificationCenter, names: [Notification.Name]) {
        tokens = names.map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                let record = NotificationRecord(
                    name: name,
                    objectID: (notification.object as AnyObject?).map(ObjectIdentifier.init),
                    isMainThread: Thread.isMainThread
                )
                self?.append(record)
            }
        }
    }

    private func append(_ record: NotificationRecord) {
        lock.lock()
        recorded.append(record)
        lock.unlock()
    }
}

private func waitUntil(
    timeout: Duration = .seconds(2),
    _ condition: @escaping @Sendable () -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !condition() {
        guard clock.now < deadline else {
            Issue.record("Timed out waiting for condition")
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}
