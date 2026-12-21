import Foundation

/// Parachute's settings in UserDefaults, by name: one list, so a key is never spelt two ways.
enum Defaults {
    enum Key: String {
        // HUD
        case hudGlass, hudGlowEnabled, hudGlowPalette, hudVisibleInRecordings
        /// Where the HUD was left: its top-left corner (Cocoa screen coordinates), so it stays put
        /// whatever the window's height. `hudPanelX`/`hudPanelY` held the bottom-left corner of a
        /// 300 pt window.
        case hudLeft, hudTop, hudPanelX, hudPanelY
        // Behaviour
        case keepPointer, cursorSpeed, speakReplies, thinking, onboarded
        case holdToCommand
        // On-device checks service
        case d1URL
    }

    static let d1URL = "http://127.0.0.1:9931"

    static func bool(_ key: Key, default value: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key.rawValue) as? Bool ?? value
    }

    static func double(_ key: Key, default value: Double) -> Double {
        UserDefaults.standard.object(forKey: key.rawValue) as? Double ?? value
    }

    static func string(_ key: Key) -> String? {
        UserDefaults.standard.string(forKey: key.rawValue)
    }

    static func has(_ key: Key) -> Bool {
        UserDefaults.standard.object(forKey: key.rawValue) != nil
    }

    static func set(_ value: Any?, for key: Key) {
        UserDefaults.standard.set(value, forKey: key.rawValue)
    }
}
