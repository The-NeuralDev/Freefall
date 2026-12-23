import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.hid

enum AccessibilityPermissions {
    static var isMacOS27OrLater: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
    }

    static var settingsPaneName: String {
        isMacOS27OrLater ? "System & App Protection Override" : "Accessibility"
    }

    static var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    /// Queries `tccd` live via IOHIDCheckAccess to avoid `CGPreflightPostEventAccess()`'s
    /// stale in-process `false` cache after the user grants permission.
    static var postEventAccessType: IOHIDAccessType {
        IOHIDCheckAccess(kIOHIDRequestTypePostEvent)
    }

    static var canPostEvents: Bool {
        if postEventAccessType == kIOHIDAccessTypeGranted {
            return true
        }
        return CGPreflightPostEventAccess()
    }

    static var postEventStatusLabel: String {
        switch postEventAccessType {
        case kIOHIDAccessTypeGranted: "granted"
        case kIOHIDAccessTypeDenied: "denied"
        default: "unknown"
        }
    }

    @discardableResult
    static func requestPostEventAccess() -> Bool {
        if postEventAccessType == kIOHIDAccessTypeGranted {
            return true
        }
        if isMacOS27OrLater {
            return false
        }
        return CGRequestPostEventAccess()
    }

    @discardableResult
    static func requestAccess(prompt: Bool = true) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt && !isMacOS27OrLater] as CFDictionary
        let axOK = AXIsProcessTrustedWithOptions(options)
        let postOK = prompt ? requestPostEventAccess() : canPostEvents
        return axOK && postOK
    }

    static func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
