import Foundation
@preconcurrency import GameController

/// Registrations and gateway IDs are scoped to this native connection.
@MainActor
final class BoosteroidGamepad {
    private static let maximumPads = 4
    private let send: ([String: Any]) -> Void
    let desktop: BoosteroidDesktopInput
    private let keyboard: () -> Void
    private let keyboardSymbolChanged: (String?) -> Void
    private let menu: () -> Void
    private let controllers: () -> [GCController]
    private let makeRumble: (GCController) -> BoosteroidRumble?
    private var observers: [NSObjectProtocol] = []
    private var nextAlias = 0
    private var pads: [BoosteroidPhysicalPad] = []
    private var desktopOwner: BoosteroidPhysicalPad?
    private var overlay = false

    init(controllers: @escaping () -> [GCController] = GCController.controllers, send: @escaping ([String: Any]) -> Void, menu: @escaping () -> Void, keyboard: @escaping () -> Void = {}, keyboardSymbolChanged: @escaping (String?) -> Void = { _ in },
         makeRumble: @escaping (GCController) -> BoosteroidRumble? = { BoosteroidRumble.forController($0) })
    {
        desktop = BoosteroidDesktopInput(send: send)
        self.keyboard = keyboard
        self.keyboardSymbolChanged = keyboardSymbolChanged
        self.controllers = controllers
        self.makeRumble = makeRumble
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
                    if disconnected, let device {
                        self.remove(device)
                    }
                    self.attachAvailable(excluding: disconnected ? device : nil)
                }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: .GCControllerUserCustomizationsDidChange, object: nil, queue: .main) { [weak self] note in
            let device = note.object as? GCController
            MainActor.assumeIsolated {
                guard let self, let device, device === self.desktopOwner?.controller else { return }
                self.keyboardSymbolChanged(device.extendedGamepad?.buttonY.sfSymbolsName)
            }
        })
        attachAvailable()
    }

    private func attachAvailable(excluding departing: GCController? = nil) {
        for controller in controllers() {
            guard !observers.isEmpty, pads.count < Self.maximumPads else { return }
            guard controller !== departing, !pads.contains(where: { $0.controller === controller }),
                  let profile = controller.extendedGamepad else { continue }
            nextAlias += 1
            let pad = BoosteroidPhysicalPad(controller: controller, profile: profile, alias: String(nextAlias), send: send)
            pads.append(pad)
            pad.installHandlers(changed: { [weak self] in self?.sample($0) }, touch: { [weak self] pad, x, y in
                guard let self, pad === desktopOwner, !overlay else { return }
                desktop.touch(x: x, y: y)
            })
            send(["type": "controller", "action": "connected", "name": pad.alias, "id": 0])
        }
    }

    func acknowledge(name: String, id: Int) {
        guard id > 0, let pad = pads.first(where: { $0.alias == name }), pad.assignedID == nil,
              !pads.contains(where: { $0.assignedID == id }) else { return }
        pad.assignedID = id
        pad.rumble = makeRumble(pad.controller)
        updateDesktopOwner()
        sample(pad)
    }

    func rumble(_ command: RumbleCommand) {
        guard !overlay, !desktop.enabled else { return }
        pads.first { $0.assignedID == command.controllerId }?.rumble?.play(command)
    }

    private func updateDesktopOwner() {
        let owner = pads.first { $0.assignedID != nil }
        guard owner !== desktopOwner else { return }
        if desktop.enabled {
            desktop.resetPointer()
            desktopOwner?.neutralize()
            if desktopOwner != nil {
                owner?.suppressHeldInputs()
            }
        }
        desktopOwner = owner
        keyboardSymbolChanged(owner?.profile.buttonY.sfSymbolsName)
    }

    func setOverlay(_ visible: Bool) {
        guard overlay != visible else { return }
        overlay = visible
        if visible {
            neutralize()
        }
        pads.forEach { $0.suppressHeldInputs() }
    }

    func setDesktop(_ enabled: Bool) {
        guard desktop.enabled != enabled else { return }
        neutralize()
        pads.forEach { $0.suppressHeldInputs() }
        desktop.setEnabled(enabled)
    }

    private func sample(_ pad: BoosteroidPhysicalPad) {
        guard !overlay, pad.assignedID != nil else { return }
        if pad.menuChordPressed(desktop: desktop.enabled) {
            menu()
            return
        }
        if desktop.enabled {
            if pad === desktopOwner {
                pad.sampleDesktop(desktop, keyboard: keyboard)
            }
        } else {
            pad.sampleGame()
        }
    }

    private func neutralize() {
        desktop.resetPointer()
        pads.forEach { $0.neutralize() }
    }

    private func remove(_ controller: GCController) {
        guard let index = pads.firstIndex(where: { $0.controller === controller }) else { return }
        let pad = pads.remove(at: index)
        updateDesktopOwner()
        pad.detach()
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        let attached = pads
        pads.removeAll()
        updateDesktopOwner()
        attached.forEach { $0.detach() }
    }
}

@MainActor
private final class BoosteroidPhysicalPad {
    let controller: GCController
    let profile: GCExtendedGamepad
    let alias: String
    var assignedID: Int?
    var rumble: BoosteroidRumble?
    private let send: ([String: Any]) -> Void
    private let touchpad: ControllerTouchpad?
    private let priorTouch: GCControllerDirectionPadValueChangedHandler?
    private let priorClick: GCControllerButtonValueChangedHandler?
    private let priorHandler: GCExtendedGamepadValueChangedHandler?
    private let priorQueue: DispatchQueue
    private let gestures: [(GCControllerButtonInput, GCControllerElement.SystemGestureState)]
    private var state = BoosteroidPadState()
    private var chordDown = false
    private var pendingMenuButton: Int?
    private var tapRelease: Task<Void, Never>?
    private var replayButton: Int?
    private var suppressedButtons = Set<ObjectIdentifier>()
    private var suppressedAxes = IndexSet()

    init(controller: GCController, profile pad: GCExtendedGamepad, alias: String, send: @escaping ([String: Any]) -> Void) {
        self.controller = controller
        profile = pad
        self.alias = alias
        self.send = send
        touchpad = controllerTouchpad(for: controller)
        priorTouch = touchpad?.surface.valueChangedHandler
        priorClick = touchpad?.button.pressedChangedHandler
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
    }

    func installHandlers(changed: @escaping (BoosteroidPhysicalPad) -> Void, touch: @escaping (BoosteroidPhysicalPad, Float, Float) -> Void) {
        controller.handlerQueue = .main
        profile.valueChangedHandler = { [weak self] _, _ in
            MainActor.assumeIsolated {
                if let self {
                    changed(self)
                }
            }
        }
        touchpad?.surface.valueChangedHandler = { [weak self] _, x, y in
            MainActor.assumeIsolated {
                if let self {
                    touch(self, x, y)
                }
            }
        }
        touchpad?.button.pressedChangedHandler = { [weak self] _, _, _ in
            MainActor.assumeIsolated {
                if let self {
                    changed(self)
                }
            }
        }
    }

    private var axes: [Float] {
        [profile.leftThumbstick.xAxis.value, -profile.leftThumbstick.yAxis.value, profile.leftTrigger.value,
         profile.rightThumbstick.xAxis.value, -profile.rightThumbstick.yAxis.value, profile.rightTrigger.value]
    }

    func suppressHeldInputs() {
        pendingMenuButton = nil
        chordDown = profile.buttonMenu.isPressed || profile.buttonOptions?.isPressed == true
        let dpad = profile.dpad
        let buttons = gestures.map(\.0) + [dpad.up, dpad.right, dpad.down, dpad.left] + [touchpad?.button].compactMap { $0 }
        suppressedButtons = Set(buttons.filter(\.isPressed).map(ObjectIdentifier.init))
        let values = axes
        suppressedAxes = IndexSet(values.indices.filter { abs(values[$0]) > 0.1 })
    }

    private func pressed(_ button: GCControllerButtonInput?) -> Bool {
        guard let button else { return false }
        let key = ObjectIdentifier(button)
        if !button.isPressed {
            suppressedButtons.remove(key)
            return false
        }
        return !suppressedButtons.contains(key)
    }

    private func activeAxes() -> [Float] {
        var values = axes
        for index in suppressedAxes {
            if abs(values[index]) <= 0.1 {
                suppressedAxes.remove(index)
            }
            values[index] = 0
        }
        return values
    }

    func menuChordPressed(desktop: Bool) -> Bool {
        guard let assignedID else { return false }
        let start = profile.buttonMenu.isPressed, select = profile.buttonOptions?.isPressed == true
        if start && select {
            guard !chordDown else { return false }
            chordDown = true
            pendingMenuButton = nil
            return true
        }
        if chordDown {
            if !start, !select {
                chordDown = false
            }
        } else if !desktop, start || select {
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
        return false
    }

    func sampleDesktop(_ desktop: BoosteroidDesktopInput, keyboard: () -> Void) {
        guard let assignedID else { return }
        let r3 = pressed(profile.rightThumbstickButton)
        let touchClick = pressed(touchpad?.button)
        desktop.click(r3 || touchClick)
        if pressed(profile.buttonY) {
            suppressedButtons.insert(ObjectIdentifier(profile.buttonY))
            keyboard()
            return
        }
        let values = activeAxes()
        let stick: [Float] = [0, 0, 0, values[3], values[4], 0]
        state.update(id: assignedID, buttons: Array(repeating: false, count: 10), axes: stick, hat: 0).forEach(send)
    }

    func sampleGame() {
        guard let assignedID else { return }
        let pad = profile
        let buttons: [GCControllerButtonInput?] = [pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY, pad.leftShoulder, pad.rightShoulder,
                                                   nil, nil, pad.leftThumbstickButton, pad.rightThumbstickButton]
        let hat = (pressed(pad.dpad.up) ? 1 : 0) | (pressed(pad.dpad.right) ? 2 : 0) |
            (pressed(pad.dpad.down) ? 4 : 0) | (pressed(pad.dpad.left) ? 8 : 0)
        state.update(id: assignedID, buttons: buttons.map(pressed), axes: activeAxes(), hat: hat).forEach(send)
    }

    private func finishTap() {
        tapRelease?.cancel()
        tapRelease = nil
        if let button = replayButton, let assignedID {
            send(["type": "controller", "action": "button", "button": button, "id": assignedID, "value": 0])
        }
        replayButton = nil
    }

    func neutralize() {
        rumble?.stop()
        finishTap()
        pendingMenuButton = nil
        guard let assignedID else { return }
        state.update(id: assignedID, buttons: Array(repeating: false, count: 10), axes: [0, 0, 0, 0, 0, 0], hat: 0).forEach(send)
    }

    func detach() {
        neutralize()
        rumble?.cleanup()
        rumble = nil
        if let assignedID {
            self.assignedID = nil
            send(["type": "controller", "action": "disconnected", "id": assignedID])
        }
        touchpad?.surface.valueChangedHandler = priorTouch
        touchpad?.button.pressedChangedHandler = priorClick
        gestures.forEach { $0.0.preferredSystemGestureState = $0.1 }
        profile.valueChangedHandler = priorHandler
        controller.handlerQueue = priorQueue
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
