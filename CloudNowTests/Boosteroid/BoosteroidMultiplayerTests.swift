@testable import CloudNow
import Foundation
import GameController
import Testing

@MainActor
private final class MultiplayerFixture {
    var devices: [GCController]
    var messages: [[String: Any]] = []
    var menus = 0
    var keyboards = 0
    var symbol: String?
    lazy var driver = BoosteroidGamepad(controllers: { [unowned self] in devices },
                                        send: { [unowned self] in messages.append($0) },
                                        menu: { [unowned self] in menus += 1 },
                                        keyboard: { [unowned self] in keyboards += 1 },
                                        keyboardSymbolChanged: { [unowned self] in symbol = $0 })

    init(count: Int = 2) {
        devices = (0 ..< count).map { _ in GCController.withExtendedGamepad() }
    }

    var registrations: [String] {
        messages.compactMap { $0["name"] as? String }
    }

    var disconnects: [Int] {
        messages.filter { $0["action"] as? String == "disconnected" }.compactMap { $0["id"] as? Int }
    }

    func values(_ id: Int, _ key: String, _ index: Int) -> [Int] {
        messages.filter { $0["id"] as? Int == id && $0[key] as? Int == index }.compactMap { $0["value"] as? Int }
    }

    func unplug(_ device: GCController) {
        devices.removeAll { $0 === device }
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: device)
    }

    func change(_ profile: GCExtendedGamepad) {
        profile.valueChangedHandler?(profile, profile.buttonA)
    }

    func startPair() {
        driver.start()
        driver.acknowledge(name: "2", id: 19)
        driver.acknowledge(name: "1", id: 7)
    }
}

extension BoosteroidIntegrationTests {
    @MainActor @Test func pendingControllersReserveSlotsAndIgnoreStaleAndDuplicateReplies() throws {
        let fixture = MultiplayerFixture(count: 5)
        let devices = fixture.devices
        let first = try #require(devices[0].extendedGamepad)
        let second = try #require(devices[1].extendedGamepad)
        let fifth = try #require(devices[4].extendedGamepad)
        let driver = fixture.driver
        defer { driver.stop() }
        driver.start()
        fixture.devices.reverse()
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: devices[4])
        #expect(fixture.registrations == ["1", "2", "3", "4"])
        #expect(fifth.valueChangedHandler == nil)
        first.buttonA.setValue(1)
        second.buttonA.setValue(1)
        driver.acknowledge(name: "2", id: 19)
        driver.acknowledge(name: "2", id: 8)
        driver.acknowledge(name: "1", id: 19)
        driver.acknowledge(name: "1", id: 0)
        driver.acknowledge(name: "virtual-1", id: 44)
        fixture.change(first)
        #expect(fixture.messages.compactMap { $0["button"] as? Int } == [0])
        fixture.unplug(devices[0])
        #expect(fixture.registrations == ["1", "2", "3", "4", "5"])
        #expect(fixture.disconnects.isEmpty)
        driver.acknowledge(name: "1", id: 9)
        fifth.buttonA.setValue(1)
        driver.acknowledge(name: "5", id: 11)
        #expect(fixture.values(11, "button", 0) == [1])
        fixture.unplug(devices[4])
        #expect(fixture.values(11, "button", 0) == [1, 0])
        #expect(fixture.values(19, "button", 0) == [1])
        #expect(fixture.disconnects == [11])
        fixture.devices.append(devices[0])
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: devices[0])
        #expect(fixture.registrations.last == "6")
        driver.acknowledge(name: "1", id: 12)
        #expect(fixture.values(12, "button", 0).isEmpty)
        driver.acknowledge(name: "6", id: 23)
        #expect(fixture.values(23, "button", 0) == [1])
        driver.stop()
        driver.acknowledge(name: "4", id: 70)
        #expect(fixture.disconnects == [11, 19, 23])
    }

    @MainActor @Test func overlayNeutralizesEveryPadAndRequiresFreshInput() throws {
        let fixture = MultiplayerFixture()
        let profiles = try fixture.devices.map { try #require($0.extendedGamepad) }
        fixture.startPair()
        defer { fixture.driver.stop() }
        for pad in profiles {
            pad.buttonB.setValue(1)
            pad.leftThumbstick.setValueForXAxis(1, yAxis: 0)
            pad.dpad.setValueForXAxis(0, yAxis: 1)
            fixture.change(pad)
        }
        fixture.driver.setOverlay(true)
        fixture.driver.setOverlay(false)
        for (pad, id) in zip(profiles, [7, 19]) {
            fixture.change(pad)
            #expect(fixture.values(id, "button", 1) == [1, 0])
            #expect(fixture.values(id, "axes", 0) == [32767, 0])
            let hats = fixture.messages.filter { $0["id"] as? Int == id }.compactMap { $0["hat"] as? Int }
            #expect(hats == [1, 0])
            pad.buttonB.setValue(0)
            pad.leftThumbstick.setValueForXAxis(0, yAxis: 0)
            fixture.change(pad)
            pad.buttonB.setValue(1)
            pad.leftThumbstick.setValueForXAxis(-1, yAxis: 0)
            fixture.change(pad)
            #expect(fixture.values(id, "button", 1) == [1, 0, 1])
            #expect(fixture.values(id, "axes", 0) == [32767, 0, -32767])
        }
    }

    @MainActor @Test func desktopPointerAndKeyboardMoveTogetherWhenOwnerLeaves() throws {
        let fixture = MultiplayerFixture()
        let first = try #require(fixture.devices[0].extendedGamepad)
        let second = try #require(fixture.devices[1].extendedGamepad)
        let click = try #require(first.rightThumbstickButton)
        let otherClick = try #require(second.rightThumbstickButton)
        first.buttonY.sfSymbolsName = "triangle.circle"
        second.buttonY.sfSymbolsName = "y.circle"
        fixture.startPair()
        defer { fixture.driver.stop() }
        fixture.driver.setDesktop(true)
        #expect(fixture.symbol == "triangle.circle")
        otherClick.setValue(1)
        fixture.change(second)
        #expect(fixture.messages.compactMap { $0["isPressed"] as? Bool }.isEmpty)
        click.setValue(1)
        fixture.change(first)
        for pad in [second, first] {
            pad.rightThumbstick.setValueForXAxis(1, yAxis: 0)
            fixture.change(pad)
            pad.buttonY.setValue(1)
            fixture.change(pad)
        }
        #expect(fixture.keyboards == 1)
        #expect(fixture.values(7, "axes", 3) == [32767])
        #expect(fixture.values(19, "axes", 3).isEmpty)
        fixture.unplug(fixture.devices[0])
        #expect(fixture.symbol == "y.circle")
        fixture.change(second)
        #expect(fixture.messages.compactMap { $0["isPressed"] as? Bool } == [true, false])
        #expect(fixture.keyboards == 1)
        #expect(fixture.values(7, "axes", 3) == [32767, 0])
        second.buttonY.setValue(0)
        second.rightThumbstick.setValueForXAxis(0, yAxis: 0)
        fixture.change(second)
        second.rightThumbstick.setValueForXAxis(-1, yAxis: 0)
        fixture.change(second)
        second.buttonY.setValue(1)
        fixture.change(second)
        #expect(fixture.values(19, "axes", 3) == [-32767])
        #expect(fixture.keyboards == 2)
        fixture.driver.setDesktop(false)
        fixture.change(second)
        #expect(fixture.values(19, "button", 3).isEmpty)
    }

    @MainActor @Test func newConnectionRequiresFreshAssignmentsForEveryController() throws {
        let fixture = MultiplayerFixture()
        let devices = fixture.devices
        let profiles = try devices.map { try #require($0.extendedGamepad) }
        fixture.startPair()
        fixture.driver.stop()
        let oldMessages = fixture.messages.count
        var sent: [[String: Any]] = []
        let replacement = BoosteroidGamepad(controllers: { devices }, send: { sent.append($0) }, menu: {})
        replacement.start()
        defer { replacement.stop() }
        #expect(sent.compactMap { $0["name"] as? String } == ["1", "2"])
        fixture.driver.acknowledge(name: "1", id: 7)
        for pad in profiles {
            pad.buttonX.setValue(1)
            fixture.change(pad)
        }
        #expect(sent.count == 2)
        replacement.acknowledge(name: "2", id: 84)
        replacement.acknowledge(name: "1", id: 20)
        #expect(sent.filter { $0["button"] as? Int == 2 }.compactMap { $0["id"] as? Int } == [84, 20])
        #expect(fixture.messages.count == oldMessages)
    }

    @MainActor @Test func menuChordAndDelayedTapsBelongToIndividualPads() async throws {
        let fixture = MultiplayerFixture()
        let first = try #require(fixture.devices[0].extendedGamepad)
        let second = try #require(fixture.devices[1].extendedGamepad)
        let options = try #require(second.buttonOptions)
        fixture.startPair()
        defer { fixture.driver.stop() }
        first.buttonMenu.setValue(1)
        fixture.change(first)
        options.setValue(1)
        fixture.change(second)
        #expect(fixture.menus == 0)
        first.buttonMenu.setValue(0)
        fixture.change(first)
        options.setValue(0)
        fixture.change(second)
        fixture.unplug(fixture.devices[0])
        #expect(fixture.values(7, "button", 7) == [1, 0])
        #expect(fixture.values(19, "button", 6) == [1])
        try await waitUntil { fixture.values(19, "button", 6) == [1, 0] }
        #expect(fixture.values(7, "button", 7) == [1, 0])
        options.setValue(1)
        second.buttonMenu.setValue(1)
        fixture.change(second)
        fixture.change(second)
        #expect(fixture.menus == 1)
    }

    @MainActor @Test func disconnectRestoresHandlersAndOldCallbacksCannotReachReplacement() throws {
        let fixture = MultiplayerFixture()
        let first = fixture.devices[0]
        let pad = try #require(first.extendedGamepad)
        let priorQueue = DispatchQueue(label: "fixture.pad")
        first.handlerQueue = priorQueue
        var restored = false
        pad.valueChangedHandler = { _, _ in restored = true }
        let gesture = pad.buttonA.preferredSystemGestureState
        fixture.startPair()
        defer { fixture.driver.stop() }
        let oldHandler = try #require(pad.valueChangedHandler)
        fixture.unplug(first)
        #expect(first.handlerQueue === priorQueue)
        #expect(pad.buttonA.preferredSystemGestureState == gesture)
        fixture.change(pad)
        #expect(restored)
        fixture.devices.append(first)
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: first)
        fixture.driver.acknowledge(name: "3", id: 42)
        pad.buttonA.setValue(1)
        oldHandler(pad, pad.buttonA)
        #expect(fixture.values(42, "button", 0).isEmpty)
        fixture.change(pad)
        #expect(fixture.values(42, "button", 0) == [1])
        fixture.driver.stop()
        #expect(fixture.disconnects == [7, 19, 42])
    }
}
