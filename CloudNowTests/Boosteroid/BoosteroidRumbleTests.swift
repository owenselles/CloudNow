@testable import CloudNow
import Foundation
import GameController
import Testing

@MainActor
private final class RecordingRumble: BoosteroidRumbleOutput {
    enum Event: Equatable {
        case motors(UInt16, UInt16)
        case stop
        case cleanup
    }

    var events: [Event] = []
    var waits: [Duration] = []
    var timers: [CheckedContinuation<Void, Never>] = []

    func makeEffect() -> BoosteroidRumble {
        BoosteroidRumble(makeOutput: { self }, wait: { duration in
            self.waits.append(duration)
            await withCheckedContinuation { self.timers.append($0) }
        })
    }

    func finishTimers() {
        for timer in timers {
            timer.resume()
        }
        timers.removeAll()
    }

    func setMotors(strong: UInt16, weak: UInt16) {
        events.append(.motors(strong, weak))
    }

    func stop() {
        events.append(.stop)
    }

    func cleanup() {
        events.append(.cleanup)
    }
}

extension BoosteroidIntegrationTests {
    @MainActor @Test func rumbleUsesMacChannelOrderAndSaturatingGain() {
        let boundary = BoosteroidRumble.decode(["id": 17, "left": 10922, "right": 10923])
        #expect(boundary == RumbleCommand(controllerId: 17, weak: .max, strong: 65532))
        let maximum = BoosteroidRumble.decode(["id": 8, "left": 65535, "right": 0])
        #expect(maximum == RumbleCommand(controllerId: 8, weak: 0, strong: .max))
        let valid: [String: Any] = ["id": 7, "left": 12, "right": 13]
        #expect(BoosteroidRumble.decode(valid) == RumbleCommand(controllerId: 7, weak: 78, strong: 72))
        for key in ["id", "left", "right"] {
            var object = valid
            object[key] = nil
            #expect(BoosteroidRumble.decode(object) == nil)
            let invalid: [Any] = [true, false, NSNull(), "1", -1, 0.25, Double.infinity, UInt64.max]
            for value in invalid {
                object[key] = value
                #expect(BoosteroidRumble.decode(object) == nil)
            }
            object[key] = key == "id" ? 0 : 65536
            #expect(BoosteroidRumble.decode(object) == nil)
        }
    }

    @MainActor @Test func rumbleRefreshCancelsOldDeadlineAndZeroStopsImmediately() async throws {
        let recorder = RecordingRumble()
        let effect = recorder.makeEffect()
        defer { effect.cleanup(); recorder.finishTimers() }
        let pulse = RumbleCommand(controllerId: 7, weak: 12, strong: 6)
        let zero = RumbleCommand(controllerId: 7, weak: 0, strong: 0)
        effect.play(zero)
        effect.play(pulse)
        try await waitUntil { recorder.timers.count == 1 }
        effect.play(pulse)
        try await waitUntil { recorder.timers.count == 2 }
        #expect(recorder.waits == [.milliseconds(300), .milliseconds(300)])
        recorder.timers.removeFirst().resume()
        await Task.yield()
        #expect(recorder.events == [.motors(6, 12), .motors(6, 12)])
        recorder.finishTimers()
        try await waitUntil { recorder.events.last == .stop }
        effect.play(pulse)
        try await waitUntil { recorder.timers.count == 1 }
        effect.play(zero)
        #expect(recorder.events.suffix(2) == [.motors(6, 12), .stop])
        effect.cleanup()
        effect.play(pulse)
        recorder.finishTimers()
        await Task.yield()
        #expect(recorder.events == [.motors(6, 12), .motors(6, 12), .stop, .motors(6, 12), .stop, .cleanup])
    }

    @MainActor @Test func nativeRumbleRoutesOnlyToActiveAssignedPads() async throws {
        let first = GCController.withExtendedGamepad()
        let second = GCController.withExtendedGamepad()
        let a = RecordingRumble(), b = RecordingRumble()
        let socket = FixtureSocket([])
        var failures = 0
        let native = BoosteroidNativeTransport(socket: socket, mode: .fullHD, present: { _ in }, menu: {}, ready: {},
                                               failure: { _ in failures += 1 }, controllers: { [first, second] },
                                               makeRumble: { ($0 === first ? a : b).makeEffect() })
        let running = Task { try? await native.run() }
        defer {
            native.stop()
            running.cancel()
            a.finishTimers()
            b.finishTimers()
        }
        let one = #"{"type":"controller","action":"rumble","id":19,"left":100,"right":1}"#
        let two = #"{"type":"controller","action":"rumble","id":3,"left":0,"right":65535}"#
        let status = #"{"type":"stream","action":"getstatus"}"#
        socket.inject(#"{"type":"stream","action":"setstatus","value":{"codec":"h264","proto":5}}"#)
        socket.inject(one)
        socket.inject(#"{"type":"controller","action":"connected","name":"2","id":3}"#)
        socket.inject(#"{"type":"controller","action":"connected","name":"1","id":19}"#)
        socket.inject(#"{"type":"controller","action":"rumble","id":1,"left":100,"right":1}"#)
        socket.inject(#"{"type":"controller","action":"rumble","id":19,"left":true,"right":1}"#)
        socket.inject(one)
        socket.inject(two)
        try await waitUntil { a.timers.count == 1 && b.timers.count == 1 }
        #expect(a.events == [.motors(600, 6)])
        #expect(b.events == [.motors(0, .max)])
        native.setOverlay(true)
        socket.inject(one)
        socket.inject(status)
        try await waitUntil { socket.messages.contains { $0["action"] as? String == "status" } }
        #expect(a.events == [.motors(600, 6), .stop])
        #expect(b.events == [.motors(0, .max), .stop])
        native.setOverlay(false)
        socket.inject(one)
        socket.inject(two)
        try await waitUntil { a.timers.count == 2 && b.timers.count == 2 }
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: first)
        #expect(a.events.suffix(2) == [.stop, .cleanup])
        #expect(b.events.last == .motors(0, .max))
        socket.inject(one)
        socket.inject(#"{"type":"controller","action":"rumble","id":3,"left":0,"right":0}"#)
        try await waitUntil { b.events.last == .stop }
        #expect(a.events.count == 5)
        socket.inject(two)
        try await waitUntil { b.timers.count == 3 }
        native.setDesktop(true)
        socket.inject(two)
        socket.inject(status)
        try await waitUntil { socket.messages.filter { $0["action"] as? String == "status" }.count == 2 }
        #expect(b.events.count == 6 && b.events.last == .stop)
        native.setDesktop(false)
        socket.inject(two)
        try await waitUntil { b.timers.count == 4 }
        await native.stop().value
        a.finishTimers()
        b.finishTimers()
        await running.value
        #expect(b.events.suffix(2) == [.stop, .cleanup])
        #expect(b.events.count == 9)
        #expect(failures == 0)
        #expect(!socket.messages.contains { $0["action"] as? String == "rumble" })
    }

    @MainActor @Test func reusedControllerIDDoesNotInheritAnOldRumbleTimer() async throws {
        let first = GCController.withExtendedGamepad()
        let replacement = GCController.withExtendedGamepad()
        let a = RecordingRumble(), b = RecordingRumble()
        let driver = BoosteroidGamepad(controllers: { [first, replacement] }, send: { _ in }, menu: {},
                                       makeRumble: { ($0 === first ? a : b).makeEffect() })
        driver.start()
        defer { driver.stop(); a.finishTimers(); b.finishTimers() }
        driver.acknowledge(name: "1", id: 7)
        let command = RumbleCommand(controllerId: 7, weak: 3, strong: 0)
        driver.rumble(command)
        try await waitUntil { a.timers.count == 1 }
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: first)
        driver.rumble(command)
        driver.acknowledge(name: "2", id: 7)
        driver.rumble(command)
        try await waitUntil { b.timers.count == 1 }
        a.finishTimers()
        await Task.yield()
        #expect(a.events == [.motors(0, 3), .stop, .cleanup])
        #expect(b.events == [.motors(0, 3)])
        driver.stop()
        driver.rumble(command)
        #expect(b.events == [.motors(0, 3), .stop, .cleanup])
    }

    @MainActor @Test func rumblePreferencesAndUnsupportedHardware() throws {
        let suite = "BoosteroidRumbleTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(BoosteroidRumble.intensity(defaults: defaults) == 1)
        defaults.set(50, forKey: BoosteroidRumble.powerKey)
        #expect(BoosteroidRumble.intensity(defaults: defaults) == 0.5)
        defaults.set(false, forKey: BoosteroidRumble.enabledKey)
        #expect(BoosteroidRumble.intensity(defaults: defaults) == nil)
        defaults.set(true, forKey: BoosteroidRumble.enabledKey)
        defaults.set(200, forKey: BoosteroidRumble.powerKey)
        #expect(BoosteroidRumble.intensity(defaults: defaults) == 1)
        var attempts = 0
        let unsupported = BoosteroidRumble(makeOutput: { attempts += 1; return nil })
        unsupported.stop()
        unsupported.play(RumbleCommand(controllerId: 1, weak: 0, strong: 0))
        #expect(attempts == 0)
        for _ in 0 ..< 10 {
            unsupported.play(RumbleCommand(controllerId: 1, weak: 1, strong: .max))
        }
        unsupported.cleanup()
        #expect(attempts == 1)
    }
}
