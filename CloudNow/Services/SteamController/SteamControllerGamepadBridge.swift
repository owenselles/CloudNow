import Foundation
@preconcurrency import GameController

/// Presents a Steam Controller as a GameController extended gamepad.
///
/// `GCController.withExtendedGamepad()` returns a snapshot controller whose elements accept
/// written values. Element handlers fire on the controller's `handlerQueue`, but writes do
/// not fire the profile's `valueChangedHandler`, which the GFN and Xbox input drivers use.
/// The bridge therefore applies each report on the current handler queue and then calls the
/// profile handler once, so drivers see the same callbacks and threading as a system
/// controller.
///
/// One delivery runs at a time. A driver can move the controller to its own queue between
/// scheduling and delivery, so each delivery first checks that it runs on the current handler
/// queue and otherwise moves to it.
final nonisolated class SteamControllerGamepadBridge: @unchecked Sendable {
    let controller: GCController

    private let lock = NSLock()
    /// Latest state received from Bluetooth; guarded by `lock`.
    private var pendingState: SteamControllerState = .neutral
    /// Whether a delivery is queued or running; guarded by `lock`.
    private var deliveryScheduled = false
    /// State last written to the controller elements; guarded by `lock`.
    private var appliedState: SteamControllerState = .neutral

    init(controller: GCController = GCController.withExtendedGamepad()) {
        self.controller = controller
    }

    /// Records the latest controller state and schedules delivery on the handler queue.
    /// Reports that arrive while a delivery is pending are coalesced into the newest one.
    func apply(_ state: SteamControllerState) {
        lock.lock()
        pendingState = state
        let shouldSchedule = !deliveryScheduled
        deliveryScheduled = true
        lock.unlock()

        if shouldSchedule {
            scheduleDelivery()
        }
    }

    private func scheduleDelivery() {
        // Drivers move a bridged controller back to the main queue or the queue it had before
        // when they detach, so the controller never holds a released driver's queue.
        let queue = controller.handlerQueue
        queue.async { [self] in
            deliverPendingState(scheduledOn: queue)
        }
    }

    /// Writes the pending state and calls the profile handler on the controller's handler queue.
    private func deliverPendingState(scheduledOn queue: DispatchQueue) {
        guard controller.handlerQueue === queue else {
            // A driver attached after this delivery was queued; deliver on its queue instead.
            scheduleDelivery()
            return
        }

        lock.lock()
        let state = pendingState
        let previous = appliedState
        lock.unlock()

        if state != previous,
           let gamepad = controller.extendedGamepad,
           let changedElement = Self.write(state, previous: previous, to: gamepad)
        {
            gamepad.valueChangedHandler?(gamepad, changedElement)
        }

        lock.lock()
        appliedState = state
        let hasNewerState = pendingState != state
        deliveryScheduled = hasNewerState
        lock.unlock()

        if hasNewerState {
            scheduleDelivery()
        }
    }

    /// Writes changed fields and returns one changed element for the profile handler.
    private static func write(
        _ state: SteamControllerState,
        previous: SteamControllerState,
        to gamepad: GCExtendedGamepad
    ) -> GCControllerElement? {
        var changedElement: GCControllerElement?

        func update(_ button: GCControllerButtonInput?, _ flag: SteamControllerButtons) {
            let isPressed = state.buttons.contains(flag)
            guard let button, isPressed != previous.buttons.contains(flag) else { return }
            button.setValue(isPressed ? 1 : 0)
            changedElement = changedElement ?? button
        }

        update(gamepad.buttonA, .a)
        update(gamepad.buttonB, .b)
        update(gamepad.buttonX, .x)
        update(gamepad.buttonY, .y)
        update(gamepad.leftShoulder, .leftShoulder)
        update(gamepad.rightShoulder, .rightShoulder)
        update(gamepad.leftThumbstickButton, .leftStickClick)
        update(gamepad.rightThumbstickButton, .rightStickClick)
        update(gamepad.buttonMenu, .menu)
        update(gamepad.buttonOptions, .view)
        // tvOS snapshot gamepads have no Home button, so the Steam button is dropped there.
        update(gamepad.buttonHome, .steam)

        let dpad = dpadVector(state.buttons)
        if dpad != dpadVector(previous.buttons) {
            gamepad.dpad.setValueForXAxis(dpad.x, yAxis: dpad.y)
            changedElement = changedElement ?? gamepad.dpad
        }
        if state.leftTrigger != previous.leftTrigger {
            gamepad.leftTrigger.setValue(state.leftTrigger)
            changedElement = changedElement ?? gamepad.leftTrigger
        }
        if state.rightTrigger != previous.rightTrigger {
            gamepad.rightTrigger.setValue(state.rightTrigger)
            changedElement = changedElement ?? gamepad.rightTrigger
        }
        if state.leftStick != previous.leftStick {
            gamepad.leftThumbstick.setValueForXAxis(state.leftStick.x, yAxis: state.leftStick.y)
            changedElement = changedElement ?? gamepad.leftThumbstick
        }
        if state.rightStick != previous.rightStick {
            gamepad.rightThumbstick.setValueForXAxis(state.rightStick.x, yAxis: state.rightStick.y)
            changedElement = changedElement ?? gamepad.rightThumbstick
        }
        return changedElement
    }

    private static func dpadVector(_ buttons: SteamControllerButtons) -> SteamControllerStick {
        func axis(_ positive: SteamControllerButtons, _ negative: SteamControllerButtons) -> Float {
            (buttons.contains(positive) ? 1 : 0) - (buttons.contains(negative) ? 1 : 0)
        }
        return SteamControllerStick(
            x: axis(.dpadRight, .dpadLeft),
            y: axis(.dpadUp, .dpadDown)
        )
    }
}
