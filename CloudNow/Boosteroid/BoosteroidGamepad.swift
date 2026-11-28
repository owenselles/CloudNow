import Foundation
@preconcurrency import GameController

/// One controller belongs to one native socket. A reconnect always gets a fresh decimal alias.
@MainActor
final class BoosteroidGamepad {
    private let send: ([String: Any]) -> Void
    let desktop: BoosteroidDesktopInput
    private let keyboard: () -> Void
    private let keyboardSymbolChanged: (String?) -> Void
    private var touchpad: ControllerTouchpad?
    private var priorTouch: GCControllerDirectionPadValueChangedHandler?
    private var priorClick: GCControllerButtonValueChangedHandler?
    private var suppressR3 = false
    private var suppressTouchClick = false
    private var suppressA = false
    private var suppressY = false
    private let menu: () -> Void
    private let controllers: () -> [GCController]
    private weak var controller: GCController?
    private var priorHandler: GCExtendedGamepadValueChangedHandler?
    private var gestures: [(GCControllerButtonInput, GCControllerElement.SystemGestureState)] = []
    private var priorQueue: DispatchQueue?
    private var observers: [NSObjectProtocol] = []
    private var nextAlias = 0
    private var assignedID: Int?
    private var state = BoosteroidPadState()
    private var overlay = false
    private var chordDown = false
    private var pendingMenuButton: Int?

    private var tapRelease: Task<Void, Never>?
    private var replayButton: Int?

    init(controllers: @escaping () -> [GCController] = GCController.controllers, send: @escaping ([String: Any]) -> Void, menu: @escaping () -> Void, keyboard: @escaping () -> Void = {}, keyboardSymbolChanged: @escaping (String?) -> Void = { _ in }) {
        desktop = BoosteroidDesktopInput(send: send)
        self.keyboard = keyboard
        self.keyboardSymbolChanged = keyboardSymbolChanged
        self.controllers = controllers
        self.send = send
        self.menu = menu
    }

    func start() {
        guard observers.isEmpty else { return }
        for event in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            observers.append(NotificationCenter.default.addObserver(forName: event, object: nil, queue: .main) { [weak self] note in
                let disconnected = note.name == .GCControllerDidDisconnect
                let device = note.object as? GCController
                MainActor.assumeIsolated {
                    guard let self, !self.observers.isEmpty else { return }
                    if disconnected, let gone = device, gone === self.controller {
                        self.detach()
                    }
                    self.attachIfPossible()
                }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: .GCControllerUserCustomizationsDidChange, object: nil, queue: .main) { [weak self] note in
            let device = note.object as? GCController
            MainActor.assumeIsolated {
                guard let self, let device, device === self.controller, self.assignedID != nil else { return }
                self.keyboardSymbolChanged(device.extendedGamepad?.buttonY.sfSymbolsName)
            }
        })
        attachIfPossible()
    }

    private func attachIfPossible() {
        guard controller == nil, let controller = controllers().first(where: { $0.extendedGamepad != nil }),
              let pad = controller.extendedGamepad else { return }
        self.controller = controller
        nextAlias += 1
        let alias = nextAlias
        priorQueue = controller.handlerQueue
        priorHandler = pad.valueChangedHandler
        gestures = [pad.buttonMenu, pad.buttonOptions, pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY,
                    pad.leftShoulder, pad.rightShoulder, pad.leftTrigger, pad.rightTrigger,
                    pad.leftThumbstickButton, pad.rightThumbstickButton].compactMap { element in
            guard let element else { return nil }
            let previous = element.preferredSystemGestureState
            element.preferredSystemGestureState = .disabled
            return (element, previous)
        }
        controller.handlerQueue = .main
        pad.valueChangedHandler = { [weak self] pad, _ in
            MainActor.assumeIsolated {
                guard let self, controller === self.controller, self.nextAlias == alias else { return }
                self.sample(pad)
            }
        }
        if let touchpad = controllerTouchpad(for: controller) {
            self.touchpad = touchpad
            priorTouch = touchpad.surface.valueChangedHandler
            priorClick = touchpad.button.pressedChangedHandler
            touchpad.surface.valueChangedHandler = { [weak self] _, x, y in
                MainActor.assumeIsolated {
                    guard let self, self.controller === controller, self.nextAlias == alias, self.assignedID != nil, !self.overlay else { return }
                    self.desktop.touch(x: x, y: y)
                }
            }
            touchpad.button.pressedChangedHandler = { [weak self] _, _, _ in
                MainActor.assumeIsolated {
                    guard let self, self.controller === controller, self.nextAlias == alias else { return }
                    self.sample(pad)
                }
            }
        }
        send(["type": "controller", "action": "connected", "name": String(alias), "id": 0])
    }

    func acknowledge(name: String, id: Int) {
        guard id > 0, assignedID == nil, controller != nil, name == String(nextAlias) else { return }
        assignedID = id
        if let pad = controller?.extendedGamepad {
            keyboardSymbolChanged(pad.buttonY.sfSymbolsName)
            sample(pad)
        }
    }

    func setOverlay(_ visible: Bool) {
        guard overlay != visible else { return }
        if visible {
            neutralize()
        }
        suppressHeldButtons()
        overlay = visible
        pendingMenuButton = nil
    }

    func setDesktop(_ enabled: Bool) {
        guard desktop.enabled != enabled else { return }
        neutralize()
        suppressHeldButtons()
        pendingMenuButton = nil
        desktop.setEnabled(enabled)
    }

    private func suppressHeldButtons() {
        let pad = controller?.extendedGamepad
        suppressR3 = pad?.rightThumbstickButton?.isPressed == true
        suppressTouchClick = touchpad?.button.isPressed == true
        suppressA = pad?.buttonA.isPressed == true
        suppressY = pad?.buttonY.isPressed == true
    }

    private func sample(_ pad: GCExtendedGamepad) {
        guard let assignedID, !overlay else { return }
        let start = pad.buttonMenu.isPressed, select = pad.buttonOptions?.isPressed == true
        if start && select {
            if !chordDown {
                chordDown = true; pendingMenuButton = nil; menu()
            }
            return
        }
        if chordDown {
            if !start, !select {
                chordDown = false
            }
        } else if !desktop.enabled, start || select {
            pendingMenuButton = start ? 7 : 6
        } else if let button = pendingMenuButton {
            finishTap()
            replayButton = button
            send(["type": "controller", "action": "button", "button": button, "id": assignedID, "value": 1])
            tapRelease = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(60)); self?.finishTap() } catch {}
            }
            pendingMenuButton = nil
        }
        let r3 = pad.rightThumbstickButton?.isPressed == true
        let touchClick = touchpad?.button.isPressed == true
        if !r3 {
            suppressR3 = false
        }
        if !touchClick {
            suppressTouchClick = false
        }
        if !pad.buttonA.isPressed {
            suppressA = false
        }
        if !pad.buttonY.isPressed {
            suppressY = false
        }
        if desktop.enabled {
            desktop.click((r3 && !suppressR3) || (touchClick && !suppressTouchClick))
            if pad.buttonY.isPressed, !suppressY {
                suppressY = true
                keyboard()
                return
            }
            let axes: [Float] = [0, 0, 0, pad.rightThumbstick.xAxis.value, -pad.rightThumbstick.yAxis.value, 0]
            state.update(id: assignedID, buttons: Array(repeating: false, count: 10), axes: axes, hat: 0).forEach(send)
            return
        }
        let buttons: [GCControllerButtonInput?] = [suppressA ? nil : pad.buttonA, pad.buttonB, pad.buttonX, suppressY ? nil : pad.buttonY, pad.leftShoulder, pad.rightShoulder,
                                                   nil, nil, pad.leftThumbstickButton, suppressR3 ? nil : pad.rightThumbstickButton]
        let hat = (pad.dpad.up.isPressed ? 1 : 0) | (pad.dpad.right.isPressed ? 2 : 0) |
            (pad.dpad.down.isPressed ? 4 : 0) | (pad.dpad.left.isPressed ? 8 : 0)
        let sticks = [pad.leftThumbstick.xAxis.value, -pad.leftThumbstick.yAxis.value, pad.leftTrigger.value,
                      pad.rightThumbstick.xAxis.value, -pad.rightThumbstick.yAxis.value, pad.rightTrigger.value]
        state.update(id: assignedID, buttons: buttons.map { $0?.isPressed == true }, axes: sticks, hat: hat).forEach(send)
    }

    private func finishTap() {
        tapRelease?.cancel()
        tapRelease = nil
        if let button = replayButton, let assignedID {
            send(["type": "controller", "action": "button", "button": button, "id": assignedID, "value": 0])
        }
        replayButton = nil
    }

    private func neutralize() {
        desktop.resetPointer()
        finishTap()
        guard let assignedID else { return }
        state.update(id: assignedID, buttons: Array(repeating: false, count: 10), axes: [0, 0, 0, 0, 0, 0], hat: 0).forEach(send)
    }

    private func detach() {
        neutralize()
        if let assignedID {
            keyboardSymbolChanged(nil)
            send(["type": "controller", "action": "disconnected", "id": assignedID])
        }
        touchpad?.surface.valueChangedHandler = priorTouch
        touchpad?.button.pressedChangedHandler = priorClick
        touchpad = nil
        priorTouch = nil
        priorClick = nil
        gestures.forEach { $0.0.preferredSystemGestureState = $0.1 }
        gestures.removeAll()
        controller?.extendedGamepad?.valueChangedHandler = priorHandler
        if let priorQueue {
            controller?.handlerQueue = priorQueue
        }
        priorHandler = nil
        priorQueue = nil
        controller = nil
        assignedID = nil
        state = BoosteroidPadState()
        pendingMenuButton = nil
        chordDown = false
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        detach()
    }
}

nonisolated struct BoosteroidPadState {
    private var lastButtons = Array(repeating: false, count: 10)
    private var lastAxes = [0, 0, -32768, 0, 0, -32768]
    private var lastHat = 0

    mutating func update(id: Int, buttons: [Bool], axes: [Float], hat: Int) -> [[String: Any]] {
        guard id > 0, buttons.count == lastButtons.count, axes.count == lastAxes.count else { return [] }
        var messages: [[String: Any]] = []
        for i in buttons.indices where buttons[i] != lastButtons[i] {
            messages.append(["type": "controller", "action": "button", "id": id, "button": i, "value": buttons[i] ? 1 : 0])
        }
        lastButtons = buttons
        for i in axes.indices {
            guard axes[i].isFinite else { continue }
            let trigger = i == 2 || i == 5
            let sample = min(1, max(trigger ? 0 : -1, axes[i]))
            let value = trigger ? Int((sample * 65534).rounded()) - 32767 : Int((sample * 32767).rounded())
            guard lastAxes[i] != value, trigger || value == 0 || abs(lastAxes[i] - value) > 1000 else { continue }
            lastAxes[i] = value
            messages.append(["type": "controller", "action": "axes", "id": id, "axes": i, "value": value])
        }
        if hat != lastHat {
            lastHat = hat
            messages.append(["type": "controller", "action": "pad", "id": id, "hat": hat])
        }
        return messages
    }
}
