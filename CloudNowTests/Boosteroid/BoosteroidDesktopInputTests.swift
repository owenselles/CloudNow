@testable import CloudNow
import Foundation
import GameController
import Testing

extension BoosteroidIntegrationTests {
    @MainActor @Test func desktopPointerHonorsVisibilityAndBalancesClicks() {
        var sent: [[String: Any]] = []
        let desktop = BoosteroidDesktopInput { sent.append($0) }
        desktop.click(true)
        desktop.setCursorVisible(true)
        #expect(sent.isEmpty)
        desktop.setCursorVisible(false)
        desktop.setEnabled(true)
        desktop.setEnabled(true)
        #expect(sent.compactMap { $0["action"] as? String } == ["connected", "cursor"])
        desktop.setCursorVisible(true)
        desktop.setCursorVisible(true)
        desktop.click(true)
        desktop.click(true)
        desktop.touch(x: 0.25, y: 0.25)
        desktop.touch(x: 0.75, y: 0.75)
        desktop.touch(x: 0, y: 0)
        desktop.touch(x: -0.75, y: -0.75)
        desktop.setEnabled(false)
        desktop.click(false)
        desktop.touch(x: -0.4, y: -0.4)
        #expect(sent.compactMap { $0["draw"] as? Bool } == [true])
        #expect(sent.compactMap { $0["control"] as? Bool } == [true, false])
        #expect(sent.compactMap { $0["btn"] as? Int } == [0, 0])
        #expect(sent.compactMap { $0["isPressed"] as? Bool } == [true, false])
        #expect(sent.compactMap { $0["offsetX"] as? Int } == [125])
        #expect(sent.compactMap { $0["offsetY"] as? Int } == [-125])
    }

    @MainActor @Test func desktopModeUsesAssignedStickAndRestoresGameplay() async throws {
        let device = GCController.withExtendedGamepad()
        let pad = try #require(device.extendedGamepad)
        let socket = FixtureSocket([])
        var keyboardCount = 0
        let native = BoosteroidNativeTransport(socket: socket, mode: .fullHD, present: { _ in }, menu: {}, ready: {}, failure: { _ in },
                                               keyboard: { keyboardCount += 1 }, controllers: { [device] })
        let running = Task { try? await native.run() }
        defer { native.stop(); running.cancel() }
        socket.inject(#"{"type":"cursor","action":"state","isVisible":true}"#)
        socket.inject(#"{"type":"stream","action":"setstatus","value":{"codec":"h264","proto":5}}"#)
        try await waitUntil { socket.messages.contains { $0["type"] as? String == "controller" && $0["action"] as? String == "connected" } }
        native.setDesktop(true)
        pad.rightThumbstick.setValueForXAxis(0.5, yAxis: 0)
        pad.buttonA.setValue(1)
        socket.inject(#"{"type":"controller","action":"connected","name":"1","id":7}"#)
        try await waitUntil { socket.messages.contains { $0["axes"] as? Int == 3 && $0["id"] as? Int == 7 } }
        pad.buttonY.setValue(1)
        pad.valueChangedHandler?(pad, pad.buttonY)
        try await waitUntil { keyboardCount == 1 }
        #expect(socket.messages.compactMap { $0["draw"] as? Bool } == [true])
        #expect(!socket.messages.contains { $0["type"] as? String == "mouse" && $0["action"] as? String == "move" })
        #expect(!socket.messages.contains { $0["action"] as? String == "button" })
        native.setOverlay(true)
        native.setDesktop(false)
        native.setOverlay(false)
        pad.buttonY.setValue(0)
        pad.valueChangedHandler?(pad, pad.buttonA)
        #expect(!socket.messages.contains { $0["button"] as? Int == 0 && $0["value"] as? Int == 1 })
        pad.buttonA.setValue(0)
        pad.valueChangedHandler?(pad, pad.buttonA)
        pad.buttonA.setValue(1)
        pad.valueChangedHandler?(pad, pad.buttonA)
        try await waitUntil { socket.messages.contains { $0["button"] as? Int == 0 && $0["value"] as? Int == 1 } }
        #expect(socket.messages.compactMap { $0["control"] as? Bool } == [true, false])
    }

    @MainActor @Test func keyboardWritesBalancedEdgesAndEditingKeysOnOneSocket() async throws {
        let socket = FixtureSocket([#"{"type":"stream","action":"setstatus","value":{"codec":"h264","proto":5}}"#])
        let device = GCController.withExtendedGamepad()
        let native = BoosteroidNativeTransport(socket: socket, mode: .fullHD, present: { _ in }, menu: {}, ready: {}, failure: { _ in }, controllers: { [device] })
        let running = Task { try? await native.run() }
        defer { native.stop(); running.cancel() }
        try await waitUntil { socket.messages.contains { $0["action"] as? String == "connected" } }
        let rejected = await withCheckedContinuation { reply in native.sendText("🐱") { reply.resume(returning: $0) } }
        #expect(rejected == .unsupportedCharacters)
        let result = await withCheckedContinuation { reply in native.sendText("A") { reply.resume(returning: $0) } }
        #expect(result == .accepted)
        for key in ControllerTextEditingKey.allCases {
            let result = await withCheckedContinuation { reply in native.sendEditingKey(key) { reply.resume(returning: $0) } }
            #expect(result == .accepted)
        }
        let keyboard = socket.messages.filter { $0["type"] as? String == "keyboard" }
        #expect(keyboard.count == 9)
        #expect(keyboard.first?["CapslockState"] as? Bool == false)
        #expect(keyboard.compactMap { $0["code"] as? Int } == [160, 65, 65, 160, 8, 8, 13, 13])
        #expect(keyboard.compactMap { $0["isPressed"] as? Bool } == [true, true, false, false, true, false, true, false])
        #expect(keyboard.compactMap { $0["id_cmd"] as? Int } == Array(1 ... 8))
        #expect(keyboard.compactMap { $0["from_udp"] as? Bool } == Array(repeating: false, count: 8))
    }

    @MainActor @Test func keyboardReportsWriteFailureAndRejectsClosedSocket() async throws {
        let negotiated = #"{"type":"stream","action":"setstatus","value":{"codec":"h264","proto":5}}"#
        let socket = FixtureSocket([negotiated]) { message in
            if message.contains("id_cmd") {
                throw URLError(.networkConnectionLost)
            }
        }
        let device = GCController.withExtendedGamepad()
        let native = BoosteroidNativeTransport(socket: socket, mode: .fullHD, present: { _ in }, menu: {}, ready: {}, failure: { _ in }, controllers: { [device] })
        let running = Task { try? await native.run() }
        defer { running.cancel() }
        try await waitUntil { socket.messages.contains { $0["action"] as? String == "connected" } }
        let result = await withCheckedContinuation { reply in native.sendText("A") { reply.resume(returning: $0) } }
        #expect(result == .sendFailed)
        await native.stop().value
        let stopped = await withCheckedContinuation { reply in native.sendEditingKey(.enter) { reply.resume(returning: $0) } }
        #expect(stopped == .sendFailed)
    }
}
