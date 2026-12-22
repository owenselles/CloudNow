import Foundation

/// Tracks a relative touch surface. A fresh contact establishes an origin without moving the remote pointer.
struct BoosteroidTouchMotion {
    private var previous: SIMD2<Float>?
    private var remainder = SIMD2<Float>.zero

    mutating func delta(x: Float, y: Float) -> SIMD2<Int>? {
        let position = SIMD2(x, -y)
        guard x.isFinite, y.isFinite, abs(x) <= 1, abs(y) <= 1, abs(x) > 0.02 || abs(y) > 0.02 else {
            self = Self()
            return nil
        }
        defer { previous = position }
        guard let previous else { return nil }
        let movement = (position - previous) * 250 + remainder
        let pixels = SIMD2<Int>(movement)
        remainder = movement - SIMD2<Float>(pixels)
        return pixels == .zero ? nil : pixels
    }
}

@MainActor
final class BoosteroidDesktopInput {
    private let send: ([String: Any]) -> Void
    private(set) var enabled = false
    private var cursorVisible = false
    private var mouseConnected = false
    private var pressed = false
    private var motion = BoosteroidTouchMotion()
    private var commandID = 0

    init(send: @escaping ([String: Any]) -> Void) {
        self.send = send
    }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        resetPointer()
        self.enabled = enabled
        if enabled, !mouseConnected {
            send(["type": "mouse", "action": "connected", "LeftBtnState": false, "MiddleBtnState": false, "RightBtnState": false])
            mouseConnected = true
        }
        send(["type": "controller", "action": "cursor", "control": enabled])
        if enabled, cursorVisible {
            drawCursor()
        }
    }

    func setCursorVisible(_ visible: Bool) {
        guard visible != cursorVisible else { return }
        cursorVisible = visible
        if enabled, visible {
            drawCursor()
        }
    }

    private func drawCursor() {
        send(["type": "controller", "action": "cursor", "draw": true])
    }

    func click(_ down: Bool) {
        guard enabled, pressed != down else { return }
        pressed = down
        send(["type": "mouse", "action": "button", "btn": 0, "isPressed": down])
    }

    func touch(x: Float, y: Float) {
        guard enabled, let delta = motion.delta(x: x, y: y) else { return }
        // A trackpad supplies relative motion without an absolute desktop position.
        send(["type": "mouse", "action": "move", "X": delta.x, "Y": delta.y,
              "offsetX": delta.x, "offsetY": delta.y, "isVisible": false, "id_cmd": nextCommandID()])
    }

    func resetPointer() {
        click(false)
        motion = BoosteroidTouchMotion()
    }

    func nextCommandID() -> Int {
        commandID += 1
        return commandID
    }
}
