import Foundation
import CoreServices
import AppKit

enum MediaAutomationPermissionHelper {
    /// Checks whether a bundle identifier corresponds to an installed application on this Mac.
    private static func isApplicationInstalled(_ bundleIdentifier: String) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) != nil
    }

    static func requestAllPermissions() {
        DispatchQueue.global(qos: .userInitiated).async {
            if isApplicationInstalled("com.spotify.client") {
                _ = requestPermission(for: "com.spotify.client")
            }
            if isApplicationInstalled("com.apple.Music") {
                _ = requestPermission(for: "com.apple.Music")
            }
        }
    }

    static func requestAndVerify() async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let hasSpotify = isApplicationInstalled("com.spotify.client")
            let hasMusic = isApplicationInstalled("com.apple.Music")
            let sp = hasSpotify ? requestPermission(for: "com.spotify.client") : false
            let am = hasMusic ? requestPermission(for: "com.apple.Music") : false
            let confirmed = sp || am || (!hasSpotify && !hasMusic)
            if confirmed {
                UserDefaults.standard.set(true, forKey: "MediaSyncConfirmed")
            }
            return confirmed
        }.value
    }

    static func isSyncConfirmed() -> Bool {
        let status = overallMusicAutomationStatus()
        if status.isSatisfied {
            return true
        }
        return UserDefaults.standard.bool(forKey: "MediaSyncConfirmed")
    }

    /// Checks the exact automation permission status for a bundle ID without displaying a prompt.
    static func checkAutomationStatus(for bundleIdentifier: String) -> PermissionStatus {
        guard isApplicationInstalled(bundleIdentifier) else {
            return .notNeeded
        }

        var targetDesc = AEDesc()
        guard let bundleIDData = bundleIdentifier.data(using: .utf8) else { return .notDetermined }
        
        let createStatus = bundleIDData.withUnsafeBytes { ptr in
            AECreateDesc(typeApplicationBundleID, ptr.baseAddress, bundleIDData.count, &targetDesc)
        }
        
        guard createStatus == noErr else { return .notDetermined }
        defer { AEDisposeDesc(&targetDesc) }

        // Query status without prompting
        let permStatus = AEDeterminePermissionToAutomateTarget(&targetDesc, typeWildCard, typeWildCard, false)
        
        if permStatus == -1743 { // errAEEventNotPermitted (user denied)
            return .denied
        } else if permStatus == noErr {
            return .granted
        } else if permStatus == -1744 { // errAEEventWouldRequireUserConsent (not yet prompted)
            return .notDetermined
        }
        // -600 (procNotFound) when target app is not currently running
        return UserDefaults.standard.bool(forKey: "MediaSyncConfirmed") ? .granted : .notDetermined
    }

    /// Evaluates overall automation status for installed music apps, distinguishing .denied from .notDetermined.
    static func overallMusicAutomationStatus() -> PermissionStatus {
        let music = checkAutomationStatus(for: "com.apple.Music")
        let spotify = checkAutomationStatus(for: "com.spotify.client")
        return determineCombinedStatus(spotify: spotify, appleMusic: music)
    }

    /// Pure helper for evaluating overall status given Spotify and Apple Music statuses.
    static func determineCombinedStatus(spotify: PermissionStatus, appleMusic: PermissionStatus) -> PermissionStatus {
        if spotify == .notNeeded && appleMusic == .notNeeded {
            return .notNeeded
        }
        if spotify == .notNeeded {
            return appleMusic
        }
        if appleMusic == .notNeeded {
            return spotify
        }
        if spotify == .granted && appleMusic == .granted {
            return .granted
        }
        if spotify == .granted || appleMusic == .granted {
            return .partiallyAuthorized
        }
        if spotify == .denied || appleMusic == .denied {
            return .denied
        }
        return .notDetermined
    }

    @discardableResult
    static func requestPermission(for bundleIdentifier: String) -> Bool {
        guard isApplicationInstalled(bundleIdentifier) else { return false }

        var targetDesc = AEDesc()
        guard let bundleIDData = bundleIdentifier.data(using: .utf8) else { return false }
        
        let createStatus = bundleIDData.withUnsafeBytes { ptr in
            AECreateDesc(typeApplicationBundleID, ptr.baseAddress, bundleIDData.count, &targetDesc)
        }
        
        if createStatus == noErr {
            let permStatus = AEDeterminePermissionToAutomateTarget(&targetDesc, typeWildCard, typeWildCard, true)
            AEDisposeDesc(&targetDesc)
            if permStatus == noErr {
                UserDefaults.standard.set(true, forKey: "MediaSyncConfirmed")
                return true
            }
            if permStatus == -1743 {
                return false
            }
        }
        
        // Only fall back to AppleScript if the target app is already running (prevents unexpectedly launching closed apps)
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty else {
            return false
        }

        let scriptSource = "tell application id \"\(bundleIdentifier)\" to return"
        guard let script = NSAppleScript(source: scriptSource) else { return false }
        
        var errorInfo: NSDictionary?
        script.executeAndReturnError(&errorInfo)
        
        if let error = errorInfo {
            print("[AutomationPermission] Request for \(bundleIdentifier) failed/denied: \(error)")
            return false
        }
        UserDefaults.standard.set(true, forKey: "MediaSyncConfirmed")
        return true
    }
}
