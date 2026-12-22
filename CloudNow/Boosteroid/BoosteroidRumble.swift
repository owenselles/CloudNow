import Foundation
import GameController

@MainActor
protocol BoosteroidRumbleOutput: AnyObject {
    func setMotors(strong: UInt16, weak: UInt16)
    func stop()
    func cleanup()
}

extension ControllerHaptics: BoosteroidRumbleOutput {}

/// One effect per acknowledged physical pad. Boosteroid's Mac client maps
/// left/right to low/high frequency and renews a 300 ms pulse on every update.
@MainActor
final class BoosteroidRumble {
    static let enabledKey = "boosteroid.controller.rumbleEnabled"
    static let powerKey = "boosteroid.controller.rumblePower"
    static let duration = Duration.milliseconds(300)

    private var makeOutput: (() -> (any BoosteroidRumbleOutput)?)?
    private let wait: @MainActor (Duration) async throws -> Void
    private var output: (any BoosteroidRumbleOutput)?
    private var expiry: Task<Void, Never>?

    init(makeOutput: @escaping () -> (any BoosteroidRumbleOutput)?, wait: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.makeOutput = makeOutput
        self.wait = wait
    }

    static func forController(_ controller: GCController, defaults: UserDefaults = .standard) -> BoosteroidRumble? {
        guard let power = intensity(defaults: defaults), controller.haptics != nil else { return nil }
        return BoosteroidRumble(makeOutput: {
            let output = ControllerHaptics(controller: controller)
            output?.setIntensityScale(power)
            return output
        })
    }

    static func intensity(defaults: UserDefaults) -> Float? {
        guard defaults.object(forKey: enabledKey) as? Bool ?? true else { return nil }
        let power = defaults.object(forKey: powerKey) as? Int ?? 100
        return power > 0 ? Float(min(100, power)) / 100 : nil
    }

    static func decode(_ object: [String: Any]) -> RumbleCommand? {
        func integer(_ key: String) -> Int? {
            guard let number = object[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return number as? Int
        }
        guard let id = integer("id"), id > 0,
              let left = integer("left"), let right = integer("right"),
              UInt16(exactly: left) != nil, UInt16(exactly: right) != nil else { return nil }
        return RumbleCommand(controllerId: id, weak: UInt16(clamping: right * 6), strong: UInt16(clamping: left * 6))
    }

    func play(_ command: RumbleCommand) {
        guard command.strong != 0 || command.weak != 0 else {
            stop()
            return
        }
        if let makeOutput {
            output = makeOutput()
            self.makeOutput = nil
        }
        guard let output else { return }
        expiry?.cancel()
        output.setMotors(strong: command.strong, weak: command.weak)
        expiry = Task { [weak self, wait] in
            do {
                try await wait(Self.duration)
                try Task.checkCancellation()
                self?.stop()
            } catch {}
        }
    }

    func stop() {
        guard let expiry else { return }
        expiry.cancel()
        self.expiry = nil
        output?.stop()
    }

    func cleanup() {
        stop()
        output?.cleanup()
        output = nil
        makeOutput = nil
    }
}
