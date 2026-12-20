import AppKit
import Foundation

/// Turns macOS's on-screen Accessibility Keyboard on and off.
///
/// macOS has no public API for this. System Settings flips `virtualKeyboardOnOff` in the
/// `com.apple.universalaccess` domain and posts
/// `UniversalAccessDomainVirtualKeyboardSettingsDidChangeNotification`, which
/// universalaccessd answers by starting or stopping Assistive Control. We do the same.
///
/// cfprefsd only lets that domain be written by a process with Full Disk Access, so the
/// write is read back: when it did not stick, `toggle()` returns `.needsFullDiskAccess`
/// and the caller sends the user to the Full Disk Access pane.
@MainActor
enum AccessibilityKeyboard {
    static let domain = "com.apple.universalaccess" as CFString
    static let key = "virtualKeyboardOnOff" as CFString
    static let changedNotification = Notification.Name("UniversalAccessDomainVirtualKeyboardSettingsDidChangeNotification")

    enum Result: Equatable {
        case changed(isOn: Bool)
        case needsFullDiskAccess
    }

    static var isOn: Bool {
        CFPreferencesAppSynchronize(domain)
        return (CFPreferencesCopyAppValue(key, domain) as? Bool) ?? false
    }

    @discardableResult
    static func set(_ on: Bool) -> Result {
        CFPreferencesSetAppValue(key, on as CFBoolean, domain)
        CFPreferencesAppSynchronize(domain)
        guard isOn == on else {
            LoggerService.shared.debug("Accessibility Keyboard: write to \(domain) refused (needs Full Disk Access)")
            return .needsFullDiskAccess
        }
        DistributedNotificationCenter.default().postNotificationName(
            changedNotification, object: nil, userInfo: nil, deliverImmediately: true)
        LoggerService.shared.debug("Accessibility Keyboard turned \(on ? "on" : "off")")
        return .changed(isOn: on)
    }

    @discardableResult
    static func toggle() -> Result { set(!isOn) }

    static func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
