import AppKit
import Combine
import Defaults
import SwiftUI

enum SneakContentType {
    case brightness
    case volume
    case backlight
    case music
    case mic
    case download
    case battery
}

struct sneakPeek {
    var show: Bool = false
    var type: SneakContentType = .music
    var value: CGFloat = 0
    var icon: String = ""
}

struct SharedSneakPeek: Codable {
    var show: Bool
    var type: String
    var value: String
    var icon: String
}

enum BrowserType {
    case chromium
    case safari
}

struct ExpandedItem {
    var show: Bool = false
    var type: SneakContentType = .download
    var value: CGFloat = 0
    var browser: BrowserType = .chromium
}

@MainActor
class NotchPulseViewCoordinator: ObservableObject {
    static let shared = NotchPulseViewCoordinator()

    @Published var currentView: NotchViews = .home
    @Published var helloAnimationRunning: Bool = false
    private var hudEnableTask: Task<Void, Never>?

    @AppStorage("firstLaunch") var firstLaunch: Bool = true
    @AppStorage("showWhatsNew") var showWhatsNew: Bool = true
    @AppStorage("musicLiveActivityEnabled") var musicLiveActivityEnabled: Bool = true
    @AppStorage("currentMicStatus") var currentMicStatus: Bool = true

    @AppStorage("alwaysShowTabs") var alwaysShowTabs: Bool = true {
        didSet {
            if !alwaysShowTabs {
                openLastTabByDefault = false
                if ShelfStateViewModel.shared.isEmpty || !Defaults[.openShelfByDefault] {
                    currentView = .home
                }
            }
        }
    }

    @AppStorage("openLastTabByDefault") var openLastTabByDefault: Bool = false {
        didSet {
            if openLastTabByDefault {
                alwaysShowTabs = true
            }
        }
    }
    
    @Default(.hudReplacement) var hudReplacement: Bool
    
    // Legacy storage for migration
    @AppStorage("preferred_screen_name") private var legacyPreferredScreenName: String?
    
    // New UUID-based storage
    @AppStorage("preferred_screen_uuid") var preferredScreenUUID: String? {
        didSet {
            if let uuid = preferredScreenUUID {
                selectedScreenUUID = uuid
            }
            NotificationCenter.default.post(name: Notification.Name.selectedScreenChanged, object: nil)
        }
    }

    @Published var selectedScreenUUID: String = NSScreen.main?.displayUUID ?? ""

    @Published var optionKeyPressed: Bool = true
    private var accessibilityObserver: Any?
    private var appBecomeActiveObserver: Any?
    private var hudReplacementCancellable: AnyCancellable?

    private init() {
        // Perform migration from name-based to UUID-based storage
        if preferredScreenUUID == nil, let legacyName = legacyPreferredScreenName {
            // Try to find screen by name and migrate to UUID
            if let screen = NSScreen.screens.first(where: { $0.localizedName == legacyName }),
               let uuid = screen.displayUUID {
                preferredScreenUUID = uuid
                NSLog("✅ Migrated display preference from name '\(legacyName)' to UUID '\(uuid)'")
            } else {
                // Fallback to main screen if legacy screen not found
                preferredScreenUUID = NSScreen.main?.displayUUID
                NSLog("⚠️ Could not find display named '\(legacyName)', falling back to main screen")
            }
            // Clear legacy value after migration
            legacyPreferredScreenName = nil
        } else if preferredScreenUUID == nil {
            // No legacy value, use main screen
            preferredScreenUUID = NSScreen.main?.displayUUID
        }
        
        selectedScreenUUID = preferredScreenUUID ?? NSScreen.main?.displayUUID ?? ""
        // Observe changes to accessibility authorization and react accordingly
        accessibilityObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name.accessibilityAuthorizationChanged,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                if Defaults[.hudReplacement] || Defaults[.inlineHUD] {
                    await MediaKeyInterceptor.shared.start(promptIfNeeded: false)
                }
            }
        }

        // Observe user-initiated changes to hudReplacement or inlineHUD (skip initial launch emission)
        hudReplacementCancellable = Publishers.Merge(
            Defaults.publisher(.hudReplacement, options: []).map { _ in () },
            Defaults.publisher(.inlineHUD, options: []).map { _ in () }
        )
        .sink { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }

                self.hudEnableTask?.cancel()
                self.hudEnableTask = nil

                if Defaults[.hudReplacement] || Defaults[.inlineHUD] {
                    BluetoothHeadphoneManager.shared.ensureBluetoothNotificationsRegistered()
                    self.hudEnableTask = Task { @MainActor in
                        let granted = await XPCHelperClient.shared.ensureAccessibilityAuthorization(promptIfNeeded: true)
                        if Task.isCancelled { return }

                        if granted {
                            await MediaKeyInterceptor.shared.start(promptIfNeeded: false)
                        }
                    }
                } else {
                    MediaKeyInterceptor.shared.stop()
                }
            }
        }

        // Re-check Accessibility & connect HUD interceptor whenever user returns from System Settings
        appBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                let authorized = await XPCHelperClient.shared.isAccessibilityAuthorized()
                if authorized && (Defaults[.hudReplacement] || Defaults[.inlineHUD]) && !MediaKeyInterceptor.shared.isIntercepting {
                    await MediaKeyInterceptor.shared.start(promptIfNeeded: false)
                }
            }
        }

        // Start background accessibility monitoring so when permission is granted, HUD automatically connects
        XPCHelperClient.shared.startMonitoringAccessibilityAuthorization(every: 2.0)

        Task { @MainActor in
            helloAnimationRunning = false

            if Defaults[.hudReplacement] || Defaults[.inlineHUD] {
                // Retry a few times to allow the XPC helper connection to warm up before checking authorization.
                for _ in 0..<8 {
                    let authorized = await XPCHelperClient.shared.isAccessibilityAuthorized()
                    if authorized {
                        await MediaKeyInterceptor.shared.start(promptIfNeeded: false)
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        }
    }
    
    @objc func sneakPeekEvent(_ notification: Notification) {
        guard let data = notification.userInfo?.first?.value as? Data,
              let decodedData = try? JSONDecoder().decode(SharedSneakPeek.self, from: data) else {
            return
        }

        let contentType: SneakContentType
        switch decodedData.type {
        case "volume": contentType = .volume
        case "backlight": contentType = .backlight
        case "mic": contentType = .mic
        default: contentType = .brightness
        }

        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        let value = CGFloat((formatter.number(from: decodedData.value) ?? 0.0).floatValue)

        toggleSneakPeek(status: decodedData.show, type: contentType, value: value, icon: decodedData.icon)
    }

    func toggleSneakPeek(
        status: Bool, type: SneakContentType, duration: TimeInterval = 1.5, value: CGFloat = 0,
        icon: String = ""
    ) {
        sneakPeekDuration = duration
        if status && type != .music {
            // Allow HUD display if either hudReplacement or inlineHUD is enabled
            if !Defaults[.hudReplacement] && !Defaults[.inlineHUD] {
                return
            }
            // Match boring.notch-main: never show a duplicate notch HUD while macOS system HUD is active
            if (type == .volume || type == .brightness || type == .backlight) && !MediaKeyInterceptor.shared.isIntercepting {
                return
            }
        }
        if status && type == .music && (MusicManager.shared.isUIActive || !Defaults[.enableMediaFeature]) {
            return
        }

        // Protect active Bluetooth battery indicator from being overridden by passive background volume updates
        if status && type == .volume && self.sneakPeek.show && self.sneakPeek.type == .battery {
            let isUserKeyEvent = Date().timeIntervalSince(VolumeManager.shared.lastChangeAt) < 0.4
            if !isUserKeyEvent {
                return
            }
        }
        let isValueOnlyUpdate = status && self.sneakPeek.show && self.sneakPeek.type == type && self.sneakPeek.icon == icon
        let anim: Animation = isValueOnlyUpdate
            ? .easeOut(duration: 0.065)
            : .interactiveSpring(response: 0.18, dampingFraction: 0.85)

        withAnimation(anim) {
            self.sneakPeek.show = status
            self.sneakPeek.type = type
            self.sneakPeek.value = value
            self.sneakPeek.icon = icon
        }

        if type == .mic {
            currentMicStatus = value == 1
        }
    }

    private var sneakPeekDuration: TimeInterval = 1.5
    private var sneakPeekTask: Task<Void, Never>?

    // Helper function to manage sneakPeek timer using Swift Concurrency
    private func scheduleSneakPeekHide(after duration: TimeInterval) {
        sneakPeekTask?.cancel()

        sneakPeekTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard let self = self, !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation {
                    self.toggleSneakPeek(status: false, type: .music)
                    self.sneakPeekDuration = 1.5
                }
            }
        }
    }

    @Published var sneakPeek: sneakPeek = .init() {
        didSet {
            if sneakPeek.show {
                scheduleSneakPeekHide(after: sneakPeekDuration)
            } else {
                sneakPeekTask?.cancel()
            }
        }
    }

    func toggleExpandingView(
        status: Bool,
        type: SneakContentType,
        value: CGFloat = 0,
        browser: BrowserType = .chromium
    ) {
        if status && type == .music && (MusicManager.shared.isUIActive || !Defaults[.enableMediaFeature]) {
            return
        }
        expandingViewTask?.cancel()
        expandingViewTask = nil
        Task { @MainActor in
            withAnimation(.smooth) {
                self.expandingView.show = status
                self.expandingView.type = type
                self.expandingView.value = value
                self.expandingView.browser = browser
            }
        }
    }

    @MainActor
    func dismissExpandingView(animated: Bool = false) {
        expandingViewTask?.cancel()
        expandingViewTask = nil
        if animated {
            withAnimation(.smooth) {
                self.expandingView.show = false
            }
        } else {
            self.expandingView.show = false
        }
    }

    private var expandingViewTask: Task<Void, Never>?

    @Published var expandingView: ExpandedItem = .init() {
        didSet {
            if expandingView.show {
                expandingViewTask?.cancel()
                let duration: TimeInterval = (expandingView.type == .download ? 2 : 3)
                let currentType = expandingView.type
                expandingViewTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(duration))
                    guard let self = self, !Task.isCancelled else { return }
                    self.toggleExpandingView(status: false, type: currentType)
                }
            } else {
                expandingViewTask?.cancel()
            }
        }
    }
    
    func showEmpty() {
        currentView = .home
    }
}
