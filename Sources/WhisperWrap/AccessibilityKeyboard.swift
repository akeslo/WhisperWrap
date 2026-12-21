import AppKit
import Foundation

/// Turns macOS's on-screen Accessibility Keyboard on and off.
///
/// macOS has no public API for this. Writing `virtualKeyboardOnOff` and posting its change
/// notification is not enough: nothing listens and starts the keyboard. UniversalAccessCore's
/// private `UAVirtualKeyboardSetEnabled` writes the settings, posts the notification and then
/// starts or stops Assistive Control, the process that draws the keyboard. We call it.
///
/// Assistive Control quits at launch unless the setting is on, and cfprefsd only lets a process
/// with Full Disk Access write that setting. A refused write still reads back as accepted inside
/// this process, so `set(_:)` checks for access before it writes.
@MainActor
enum AccessibilityKeyboard {
    private static let domain = "com.apple.universalaccess" as CFString
    private static let processBundleID = "com.apple.inputmethod.AssistiveControl"

    enum Result: Equatable {
        case changed(isOn: Bool)
        case needsFullDiskAccess
        /// The setting changed but the keyboard did not follow, or this macOS lacks the private calls.
        case failed
    }

    /// The private calls; nil when this macOS does not have them.
    private struct API {
        typealias Getter = @convention(c) () -> Bool
        /// (keyboard on, dwell on, start/stop the keyboard process, start/stop the dwell process)
        typealias SetEnabled = @convention(c) (Bool, Bool, Bool, Bool) -> Void
        /// (keyboard process, dwell process)
        typealias StartStop = @convention(c) (Bool, Bool) -> Void

        let isEnabled, isDwellEnabled, isSwitchControlEnabled: Getter
        let setEnabled: SetEnabled
        let startStop: StartStop

        init?() {
            guard let lib = dlopen("/System/Library/PrivateFrameworks/UniversalAccess.framework/Versions/A/Frameworks/UniversalAccessCore.framework/Versions/A/UniversalAccessCore", RTLD_LAZY),
                  let isEnabled = dlsym(lib, "UAVirtualKeyboardIsEnabled"),
                  let isDwellEnabled = dlsym(lib, "UADwellIsEnabled"),
                  let isSwitchControlEnabled = dlsym(lib, "UASwitchControlIsEnabled"),
                  let setEnabled = dlsym(lib, "UAVirtualKeyboardSetEnabled"),
                  let startStop = dlsym(lib, "UAVirtualKeyboardStartStopProcessesAsNeeded")
            else { return nil }
            self.isEnabled = unsafeBitCast(isEnabled, to: Getter.self)
            self.isDwellEnabled = unsafeBitCast(isDwellEnabled, to: Getter.self)
            self.isSwitchControlEnabled = unsafeBitCast(isSwitchControlEnabled, to: Getter.self)
            self.setEnabled = unsafeBitCast(setEnabled, to: SetEnabled.self)
            self.startStop = unsafeBitCast(startStop, to: StartStop.self)
        }
    }

    private static let api = API()

    private static var isSettingOn: Bool {
        CFPreferencesAppSynchronize(domain)
        return api?.isEnabled() ?? false
    }

    /// Opens the settings file for writing, without writing: macOS refuses that without Full Disk Access.
    private static var canWriteSetting: Bool {
        let fd = open(NSHomeDirectory() + "/Library/Preferences/com.apple.universalaccess.plist", O_RDWR)
        guard fd >= 0 else { return errno != EPERM && errno != EACCES }
        close(fd)
        return true
    }

    private static var processes: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: processBundleID)
    }

    /// True when the setting is on and the process that draws the keyboard is running.
    static var isOn: Bool { isSettingOn && !processes.isEmpty }

    static func set(_ on: Bool) async -> Result {
        guard let api else { return .failed }
        guard canWriteSetting else {
            LoggerService.shared.debug("Accessibility Keyboard: no write access to its setting (needs Full Disk Access)")
            return .needsFullDiskAccess
        }
        api.setEnabled(on, api.isDwellEnabled(), true, false)
        // setEnabled does nothing when the setting already had this value; this catches the process up.
        api.startStop(true, false)

        // Assistive Control also runs Switch Control and Dwell, so it may have to stay after "off".
        if !on && (api.isSwitchControlEnabled() || api.isDwellEnabled()) { return .changed(isOn: false) }
        if await processRuns(on, within: on ? 5 : 1) { return .changed(isOn: on) }
        if !on {
            // macOS 27 ignores the framework's quit message from other apps; a normal quit works.
            // Ask more than once: it ignores a quit that arrives while it is still launching.
            for _ in 0..<5 {
                processes.forEach { $0.terminate() }
                if await processRuns(false, within: 1) { return .changed(isOn: false) }
            }
        }
        LoggerService.shared.debug("Accessibility Keyboard: setting is \(on) but Assistive Control did not follow")
        return .failed
    }

    /// Waits for the keyboard process to be running (or gone).
    private static func processRuns(_ expected: Bool, within seconds: Int) async -> Bool {
        for _ in 0..<(seconds * 10) {
            if processes.isEmpty != expected { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    static func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
