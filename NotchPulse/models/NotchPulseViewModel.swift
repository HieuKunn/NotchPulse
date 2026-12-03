import Combine
import Defaults
import SwiftUI

class NotchPulseViewModel: NSObject, ObservableObject {
    static let notchSpring = Animation.interactiveSpring(response: 0.38, dampingFraction: 0.8)
    static let notchCloseSpring = Animation.interactiveSpring(response: 0.38, dampingFraction: 0.8)

    @ObservedObject var coordinator = NotchPulseViewCoordinator.shared
    @ObservedObject var detector = FullscreenMediaDetector.shared

    let animationLibrary: NotchPulseAnimations = .init()
    let animation: Animation?

    @Published var contentType: ContentType = .normal
    @Published private(set) var notchState: NotchState = .closed
    /// Display-local tab selection. The global coordinator still owns app-wide
    /// preferences, but an all-displays setup must not make every notch switch
    /// tabs when one display is interacted with.
    @Published var currentView: NotchViews = .home

    @Published var dragDetectorTargeting: Bool = false
    @Published var dropZoneTargeting: Bool = false
    @Published var shareDropTargeting: Bool = false
    @Published var shelfDropTargeting: Bool = false
    @Published var dropEvent: Bool = false
    @Published var anyDropZoneTargeting: Bool = false
    @Published var isCurrentlyDraggingGlobal: Bool = false
    @Published var customOpenHeight: CGFloat? = nil
    var effectiveOpenHeight: CGFloat {
        if currentView == .clipboard {
            return ClipboardNotchView.preferredHeight
        }
        return customOpenHeight ?? notchSize.height
    }
    var cancellables: Set<AnyCancellable> = []
    
    @Published var hideOnClosed: Bool = false
    @Published var isHoverRevealed: Bool = false
    private var postFullscreenSizeRefreshTask: Task<Void, Never>?

    @Published var isBatteryPopoverActive: Bool = false
    @Published var isShelfPinned: Bool = false
    @Published var isCalendarPinned: Bool = false
    @Published var isCalendarFullMonthExpanded: Bool = false
    
    @Published var featureTourTarget: String? = nil

    @Published var screenUUID: String?
    @Published public private(set) var lastOpenedAt: Date = .distantPast

    @Published var notchSize: CGSize = getClosedNotchSize()
    @Published var closedNotchSize: CGSize = getClosedNotchSize()
    
    let webcamManager = WebcamManager.shared
    @Published var isCameraExpanded: Bool = false
    @Published var isRequestingAuthorization: Bool = false
    
    deinit {
        destroy()
    }

    func destroy() {
        postFullscreenSizeRefreshTask?.cancel()
        postFullscreenSizeRefreshTask = nil
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    init(screenUUID: String? = nil) {
        animation = animationLibrary.animation

        super.init()
        
        self.screenUUID = screenUUID
        notchSize = getClosedNotchSize(screenUUID: screenUUID)
        closedNotchSize = notchSize

        // Actual shelf drop-zones and the drag-detector trigger anyDropZoneTargeting.
        Publishers.MergeMany(
            $shareDropTargeting.map { _ in () },
            $shelfDropTargeting.map { _ in () },
            $dropZoneTargeting.map { _ in () },
            $dragDetectorTargeting.map { _ in () }
        )
        .map { [weak self] _ -> Bool in
            guard let self = self else { return false }
            return self.shareDropTargeting || self.shelfDropTargeting || self.dropZoneTargeting || self.dragDetectorTargeting
        }
        .assign(to: \.anyDropZoneTargeting, on: self)
        .store(in: &cancellables)

        setupDetectorObserver()
    }
    
    private func setupDetectorObserver() {
        // Publisher for the user’s fullscreen detection setting
        let enabledPublisher = Defaults
            .publisher(.hideNotchOption)
            .map(\.newValue)
            .map { $0 != .never }
            .removeDuplicates()

        // Publisher for the current screen UUID (non-nil, distinct)
        let screenPublisher = $screenUUID
            .compactMap { $0 }
            .removeDuplicates()

        // Publisher for fullscreen status dictionary
        let fullscreenStatusPublisher = detector.$fullscreenStatus
            .removeDuplicates()

        let lockScreenPublisher = LockScreenWakeObserver.shared.$isScreenLocked
            .removeDuplicates()

        // Combine all four: screen UUID, fullscreen status, enabled setting, and lock screen status
        Publishers.CombineLatest4(screenPublisher, fullscreenStatusPublisher, enabledPublisher, lockScreenPublisher)
            .map { screenUUID, fullscreenStatus, enabled, isLocked in
                let isFullscreen = fullscreenStatus[screenUUID] ?? false
                let actuallyLocked = isLocked || NotchPulseLockMonitor.isScreenActuallyLocked()
                if actuallyLocked {
                    return false
                }
                return enabled && isFullscreen
            }
            .receive(on: RunLoop.main)
            .sink { [weak self] shouldHide in
                guard let self else { return }
                let wasHidden = self.hideOnClosed
                guard wasHidden != shouldHide || (shouldHide && (self.isHoverRevealed || self.notchState == .open)) else {
                    return
                }
                self.postFullscreenSizeRefreshTask?.cancel()
                self.postFullscreenSizeRefreshTask = nil

                withAnimation(Self.notchSpring) {
                    self.hideOnClosed = shouldHide
                    if shouldHide {
                        self.isHoverRevealed = false
                        if self.notchState == .open {
                            self.close(force: true)
                        }
                    } else {
                        self.isHoverRevealed = false
                        if self.notchState == .closed {
                            let updatedClosed = getClosedNotchSize(screenUUID: self.screenUUID)
                            self.closedNotchSize = updatedClosed
                            self.notchSize = updatedClosed
                        }
                    }
                }

                if wasHidden && !shouldHide {
                    (NSApp.delegate as? AppDelegate)?.ensureNotchWindowVisible(forScreenUUID: self.screenUUID)
                    self.postFullscreenSizeRefreshTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(300))
                        guard let self, !Task.isCancelled, !self.hideOnClosed else { return }
                        if self.notchState == .closed {
                            let refreshed = getClosedNotchSize(screenUUID: self.screenUUID)
                            if refreshed != self.closedNotchSize {
                                withAnimation(Self.notchSpring) {
                                    self.closedNotchSize = refreshed
                                    self.notchSize = refreshed
                                }
                            }
                        }
                        (NSApp.delegate as? AppDelegate)?.ensureNotchWindowVisible(forScreenUUID: self.screenUUID)
                    }
                }
            }
            .store(in: &cancellables)

        DistributedNotificationCenter.default().publisher(for: NSNotification.Name("com.apple.screenIsLocked"))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                withAnimation(.smooth) {
                    self?.hideOnClosed = false
                    self?.isHoverRevealed = false
                }
            }
            .store(in: &cancellables)

        DistributedNotificationCenter.default().publisher(for: NSNotification.Name("com.apple.screenIsUnlocked"))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self = self else { return }
                FullscreenMediaDetector.shared.reevaluate()
                let isFullscreen = self.detector.fullscreenStatus[self.screenUUID ?? ""] ?? false
                let enabled = Defaults[.hideNotchOption] != .never
                withAnimation(.smooth) {
                    self.hideOnClosed = enabled && isFullscreen
                    self.isHoverRevealed = false
                }
            }
            .store(in: &cancellables)
    }

    // Computed property for effective notch height
    var effectiveClosedNotchHeight: CGFloat {
        return closedNotchSize.height
    }

    var chinHeight: CGFloat {
        if !Defaults[.hideTitleBar] || Defaults[.notchStyle] == .dynamicIsland {
            return 0
        }

        guard let currentScreen = screenUUID.flatMap({ NSScreen.screen(withUUID: $0) }) else {
            return 0
        }

        if notchState == .open { return 0 }

        let menuBarHeight = currentScreen.frame.maxY - currentScreen.visibleFrame.maxY
        let currentHeight = effectiveClosedNotchHeight

        if currentHeight == 0 { return 0 }

        return max(0, menuBarHeight - currentHeight)
    }

    func toggleCameraPreview() {
        if isRequestingAuthorization {
            return
        }

        switch webcamManager.authorizationStatus {
        case .authorized:
            if isCameraExpanded || webcamManager.isSessionRunning {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                    isCameraExpanded = false
                }
                webcamManager.stopSession()
            } else if webcamManager.cameraAvailable {
                if currentView != .home {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                        currentView = .home
                    }
                }
                withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                    isCameraExpanded = true
                }
                webcamManager.startSession()
            }

        case .denied, .restricted:
            DispatchQueue.main.async {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)

                let alert = NSAlert()
                alert.messageText = "Camera Access Required"
                alert.informativeText = "Please allow camera access in System Settings."
                alert.addButton(withTitle: "Open Settings")
                alert.addButton(withTitle: "Cancel")

                if alert.runModal() == .alertFirstButtonReturn {
                    PermissionsManager.shared.openSystemSettings(for: .camera)
                }

                NSApp.setActivationPolicy(.accessory)
                NSApp.deactivate()
            }

        case .notDetermined:
            isRequestingAuthorization = true
            webcamManager.checkAndRequestVideoAuthorization()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                self.isRequestingAuthorization = false
            }

        default:
            break
        }
    }
    
    func isMouseHovering(position: NSPoint = NSEvent.mouseLocation) -> Bool {
        if hideOnClosed && !isHoverRevealed && !NotchPulseLockMonitor.isScreenActuallyLocked() && notchState == .closed { return false }
        guard let frame = getScreenFrame(screenUUID) else { return false }
        let screen = resolveScreen(screenUUID: screenUUID)
        let isDynamicIsland = Defaults[.notchStyle] == .dynamicIsland
        let topOffset = isDynamicIsland
            ? effectiveDynamicIslandTopOffset(for: screen)
            : 0
        let currentWidth = notchState == .open ? (isDynamicIsland ? notchSize.width : (notchSize.width + cornerRadiusInsets.opened.top * 2)) : (isDynamicIsland ? compactDynamicIslandWidth : closedNotchSize.width)
        let currentHeight = notchState == .open ? effectiveOpenHeight : (isDynamicIsland ? 32 : closedNotchSize.height)
        
        let extraPad: CGFloat = (notchState == .closed && Defaults[.extendHoverArea]) ? CGFloat(Defaults[.hoverAreaPadding]) : 0
        let baseY = frame.maxY - currentHeight - topOffset - extraPad
        let baseX = frame.midX - currentWidth / 2 - extraPad
        let totalW = currentWidth + (extraPad * 2)
        
        return position.y >= baseY && position.y <= frame.maxY && position.x >= baseX && position.x <= baseX + totalW
    }

    func open(targetView: NotchViews? = nil) {
        if let targetView {
            currentView = targetView
        } else if !coordinator.openLastTabByDefault {
            currentView = .home
        }

        isCalendarFullMonthExpanded = false
        self.coordinator.dismissExpandingView(animated: false)
        self.coordinator.sneakPeek.show = false
        self.notchSize = openNotchSize
        self.notchState = .open
        if currentView == .clipboard {
            self.customOpenHeight = ClipboardNotchView.preferredHeight
        } else if currentView == .audio {
            self.customOpenHeight = AudioHubNotchView.calculateHeight(selectedTab: AudioDeviceManager.shared.selectedTab)
        } else if currentView == .display {
            self.customOpenHeight = DisplayHubNotchView.calculateHeight()
        } else {
            self.customOpenHeight = nil
        }
        
        lastOpenedAt = Date()
        MusicManager.shared.isUIActive = true
        // If a track is already actively playing, the continuous stream keeps it accurate;
        // avoid firing a redundant snapshot query that could temporarily flash empty playback state.
        if !MusicManager.shared.isPlaying || MusicManager.shared.songTitle.isEmpty {
            MusicManager.shared.forceUpdate()
        }

    }

    func close(force: Bool = false) {
        // Keep notch open during feature tour unless forced (e.g. dismissing tour)
        if !force && FeatureTourController.shared.isTourActive {
            return
        }
        // Refusing a close must not partially reset the currently open view.
        // In particular, sharing may hold the notch open for an extended time.
        if !force && SharingStateManager.shared.preventNotchClose {
            return
        }
        // Drag state is display-local. A drag over one display must keep only
        // that display's notch alive and must not block independent notches.
        if !force && (isCurrentlyDraggingGlobal || anyDropZoneTargeting || dropEvent) {
            return
        }
        if !force && MenuTrackingManager.shared.isMenuTracking {
            return
        }
        if !force && currentView == .shelf && ShelfSelectionModel.shared.hasSelection {
            return
        }
        self.customOpenHeight = nil
        isCalendarPinned = false
        isCalendarFullMonthExpanded = false
        if force {
            isShelfPinned = false
        }
        guard force || notchState != .closed else { return }
        self.notchSize = getClosedNotchSize(screenUUID: self.screenUUID)
        self.closedNotchSize = self.notchSize
        self.notchState = .closed
        self.isBatteryPopoverActive = false
        self.coordinator.dismissExpandingView(animated: false)
        self.coordinator.sneakPeek.show = false

        self.dragDetectorTargeting = false
        self.dropZoneTargeting = false
        self.shareDropTargeting = false
        self.shelfDropTargeting = false
        self.anyDropZoneTargeting = false
        self.isCurrentlyDraggingGlobal = false
        self.dropEvent = false

        let anotherDisplayIsOpen = (NSApp.delegate as? AppDelegate)?.viewModels.values.contains {
            $0 !== self && $0.notchState == .open
        } == true
        if !LockScreenMediaWindow.shared.isWindowVisible && !anotherDisplayIsOpen {
            MusicManager.shared.isUIActive = false
        }
        Task(priority: .background) {
            ThumbnailService.shared.clearCache()
        }

        if self.isCameraExpanded || self.webcamManager.isSessionRunning {
            self.isCameraExpanded = false
            self.webcamManager.stopSession()
        }

        // Reset currentView to .home on close quietly after the collapse completes (350ms),
        // preventing internal tab-switch animations from clashing with the notch collapse animation
        if !SharingStateManager.shared.preventNotchClose && (force || (!coordinator.openLastTabByDefault && !isShelfPinned && !isCalendarPinned)) {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard let self = self, self.notchState == .closed else { return }
                self.currentView = .home
            }
        }
    }

    func closeHello() {
        Task { @MainActor in
            withAnimation(animationLibrary.animation) {
                coordinator.helloAnimationRunning = false
                close()
            }
        }
    }
}
