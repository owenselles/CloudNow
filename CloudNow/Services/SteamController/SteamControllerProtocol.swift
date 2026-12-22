import Foundation

/// Bluetooth LE identifiers for the 2026 Steam Controller.
///
/// The controller exposes a Valve vendor service next to its standard HID service. Input
/// reports arrive as notifications on one input characteristic, settings are written as
/// feature reports to the report characteristic, and each output report has its own
/// characteristic whose UUID adds 0x35 to the report ID.
///
/// The identifiers and report layout follow SDL's Steam Controller driver
/// (`src/joystick/hidapi/SDL_hidapi_steam_triton.c` and `src/hidapi/ios/hid.m`, zlib license).
nonisolated enum SteamControllerBluetooth {
    static let serviceUUID = "100F6C32-1735-4313-B402-38567131E5F3"
    /// Device Information service; used to find controllers that tvOS already connected.
    static let deviceInformationServiceUUID = "180A"
    /// Input report 0x45.
    static let stateCharacteristicUUID = "100F6C7A-1735-4313-B402-38567131E5F3"
    /// Input report 0x47, sent by newer firmware. Same layout for the fields CloudNow reads.
    static let timestampedStateCharacteristicUUID = "100F6C7C-1735-4313-B402-38567131E5F3"
    /// Input report of the 2015 Steam Controller, which CloudNow does not support.
    static let firstGenerationInputCharacteristicUUID = "100F6C33-1735-4313-B402-38567131E5F3"
    /// Feature reports (settings).
    static let reportCharacteristicUUID = "100F6C34-1735-4313-B402-38567131E5F3"
    /// Output report 0x80 (rumble): 0x80 + 0x35 = 0xB5.
    static let rumbleCharacteristicUUID = "100F6CB5-1735-4313-B402-38567131E5F3"
    /// Advertised and GAP name prefix shared by Valve controllers.
    static let namePrefix = "Steam"

    static func isSteamControllerName(_ name: String?) -> Bool {
        name?.hasPrefix(namePrefix) ?? false
    }
}

/// Buttons in a Steam Controller input report, keyed by their bit in the report's button word.
nonisolated struct SteamControllerButtons: OptionSet, Hashable, Sendable {
    let rawValue: UInt32

    static let a = SteamControllerButtons(rawValue: 0x0000_0001)
    static let b = SteamControllerButtons(rawValue: 0x0000_0002)
    static let x = SteamControllerButtons(rawValue: 0x0000_0004)
    static let y = SteamControllerButtons(rawValue: 0x0000_0008)
    static let quickAccess = SteamControllerButtons(rawValue: 0x0000_0010)
    static let rightStickClick = SteamControllerButtons(rawValue: 0x0000_0020)
    /// SDL maps this bit to Start.
    static let menu = SteamControllerButtons(rawValue: 0x0000_0040)
    static let rightPaddle1 = SteamControllerButtons(rawValue: 0x0000_0080)
    static let rightPaddle2 = SteamControllerButtons(rawValue: 0x0000_0100)
    static let rightShoulder = SteamControllerButtons(rawValue: 0x0000_0200)
    static let dpadDown = SteamControllerButtons(rawValue: 0x0000_0400)
    static let dpadRight = SteamControllerButtons(rawValue: 0x0000_0800)
    static let dpadLeft = SteamControllerButtons(rawValue: 0x0000_1000)
    static let dpadUp = SteamControllerButtons(rawValue: 0x0000_2000)
    /// SDL maps this bit to Back.
    static let view = SteamControllerButtons(rawValue: 0x0000_4000)
    static let leftStickClick = SteamControllerButtons(rawValue: 0x0000_8000)
    static let steam = SteamControllerButtons(rawValue: 0x0001_0000)
    static let leftPaddle1 = SteamControllerButtons(rawValue: 0x0002_0000)
    static let leftPaddle2 = SteamControllerButtons(rawValue: 0x0004_0000)
    static let leftShoulder = SteamControllerButtons(rawValue: 0x0008_0000)
    static let rightTrackpadClick = SteamControllerButtons(rawValue: 0x0040_0000)
    static let leftTrackpadClick = SteamControllerButtons(rawValue: 0x0400_0000)
}

nonisolated struct SteamControllerStick: Equatable, Sendable {
    /// -1 (left) to 1 (right).
    var x: Float
    /// -1 (down) to 1 (up), matching GameController.
    var y: Float

    static let centered = SteamControllerStick(x: 0, y: 0)
}

/// The gamepad fields CloudNow forwards from one Steam Controller input report.
nonisolated struct SteamControllerState: Equatable, Sendable {
    var buttons: SteamControllerButtons
    /// 0 (released) to 1 (fully pulled).
    var leftTrigger: Float
    var rightTrigger: Float
    var leftStick: SteamControllerStick
    var rightStick: SteamControllerStick

    static let neutral = SteamControllerState(
        buttons: [],
        leftTrigger: 0,
        rightTrigger: 0,
        leftStick: .centered,
        rightStick: .centered
    )
}

/// Decodes the payload of input reports 0x45 and 0x47. Bluetooth notifications carry the
/// report without its ID byte. Both formats share the button, trigger, and stick fields:
///
/// | Offset | Field |
/// | --- | --- |
/// | 0 | sequence number (UInt8) |
/// | 1 | buttons (UInt32, little endian) |
/// | 5, 7 | left and right trigger (Int16, 0...32767) |
/// | 9, 11 | left stick X and Y (Int16, up is positive) |
/// | 13, 15 | right stick X and Y (Int16, up is positive) |
///
/// Trackpad and motion fields follow and differ between the two formats. Both reports are 45
/// bytes; the parser needs only the first 17.
nonisolated enum SteamControllerReportParser {
    static let reportLength = 45
    static let minimumLength = 17

    static func state(from report: Data) -> SteamControllerState? {
        guard report.count >= minimumLength else { return nil }
        let bytes = [UInt8](report.prefix(minimumLength))

        func uint32(at offset: Int) -> UInt32 {
            UInt32(bytes[offset])
                | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16
                | UInt32(bytes[offset + 3]) << 24
        }

        func int16(at offset: Int) -> Int16 {
            Int16(bitPattern: UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8)
        }

        func axis(at offset: Int) -> Float {
            min(max(Float(int16(at: offset)) / Float(Int16.max), -1), 1)
        }

        func trigger(at offset: Int) -> Float {
            min(max(Float(int16(at: offset)) / Float(Int16.max), 0), 1)
        }

        return SteamControllerState(
            buttons: SteamControllerButtons(rawValue: uint32(at: 1)),
            leftTrigger: trigger(at: 5),
            rightTrigger: trigger(at: 7),
            leftStick: SteamControllerStick(x: axis(at: 9), y: axis(at: 11)),
            rightStick: SteamControllerStick(x: axis(at: 13), y: axis(at: 15))
        )
    }
}

/// Payloads CloudNow writes to the controller. Bluetooth writes omit the HID report ID.
nonisolated enum SteamControllerCommand {
    /// HID feature reports are 64 bytes including the report ID; SDL writes 64 bytes after it.
    static let featureReportLength = 64

    private static let setSettingsValuesMessage: UInt8 = 0x87
    private static let lizardModeSetting: UInt8 = 9
    private static let lizardModeOff: UInt16 = 0

    /// Turns off the controller's keyboard-and-mouse emulation. The controller re-enables it
    /// after a few seconds without this message, so the host resends it periodically.
    static func disableLizardMode() -> Data {
        var bytes = [UInt8](repeating: 0, count: featureReportLength)
        bytes[0] = setSettingsValuesMessage
        // One setting: setting number (UInt8) followed by its value (UInt16).
        bytes[1] = 3
        bytes[2] = lizardModeSetting
        bytes[3] = UInt8(truncatingIfNeeded: lizardModeOff)
        bytes[4] = UInt8(truncatingIfNeeded: lizardModeOff >> 8)
        return Data(bytes)
    }

    /// Rumble output report 0x80 without its ID: type, intensity, then speed and gain for
    /// the left (low-frequency) and right (high-frequency) motors.
    static func rumble(lowFrequency: UInt16, highFrequency: UInt16) -> Data {
        Data([
            0, // type
            0, 0, // intensity
            UInt8(truncatingIfNeeded: lowFrequency),
            UInt8(truncatingIfNeeded: lowFrequency >> 8),
            0, // left gain
            UInt8(truncatingIfNeeded: highFrequency),
            UInt8(truncatingIfNeeded: highFrequency >> 8),
            0, // right gain
        ])
    }
}
