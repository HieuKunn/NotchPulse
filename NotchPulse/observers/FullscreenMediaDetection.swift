import Cocoa
import Foundation
import Combine
import Defaults

// MARK: - FullScreenMonitor (Embedded from MacroVisionKit)

public actor FullScreenMonitor {
    public static let shared = FullScreenMonitor()
    
    // MARK: - Public Types
    public struct SpaceInfo: Equatable, Sendable {
        public let runningApps: [String]
        public let screenUUID: String?
        
        public var debugDescription: String {
            let screenName = screenUUID.map { String($0.prefix(8)) } ?? "Unknown"
            let apps = runningApps.isEmpty ? "Unknown" : runningApps.joined(separator: ", ")
            return "Screen: \(screenName) - Full Screen: \(apps)"
        }
        
        public static func == (lhs: SpaceInfo, rhs: SpaceInfo) -> Bool {
            return lhs.runningApps == rhs.runningApps &&
                   lhs.screenUUID == rhs.screenUUID
        }
    }
    
    // MARK: - Properties
    private var fullscreenSpaces: [SpaceInfo] = []
    private var spaceChangesContinuation: AsyncStream<[SpaceInfo]>.Continuation?
    private nonisolated(unsafe) var workspaceObserverTokens: [NSObjectProtocol] = []
    private nonisolated(unsafe) var defaultCenterObserverTokens: [NSObjectProtocol] = []
    private var settleRefreshTask: Task<Void, Never>?
    private var fullscreenWatchdogTask: Task<Void, Never>?
    
    // MARK: - Initialization
    private init() {
        let initialSpaces = Self.detectSpaces()
        fullscreenSpaces = initialSpaces
        setupObservers()
        if !initialSpaces.isEmpty {
            Task { [weak self] in
                await self?.syncFullscreenWatchdog()
            }
        }
    }
    
    deinit {
        settleRefreshTask?.cancel()
        fullscreenWatchdogTask?.cancel()
        spaceChangesContinuation?.finish()
        removeObservers()
    }
    
    // MARK: - Private Methods
    private nonisolated func setupObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let workspaceNotifications: [NSNotification.Name] = [
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didDeactivateApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
            NSWorkspace.didWakeNotification
        ]

        workspaceObserverTokens = workspaceNotifications.map { name in
            workspaceCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { [weak self] in
                    await self?.scheduleSpaceRefresh()
                }
            }
        }

        let screenChangeToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { [weak self] in
                await self?.scheduleSpaceRefresh()
            }
        }

        defaultCenterObserverTokens = [screenChangeToken]
    }
    
    private nonisolated func removeObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceObserverTokens {
            workspaceCenter.removeObserver(token)
        }
        workspaceObserverTokens.removeAll()

        for token in defaultCenterObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
        defaultCenterObserverTokens.removeAll()
    }

    public func refreshNow() {
        scheduleSpaceRefresh()
    }

    private func scheduleSpaceRefresh() {
        updateSpaceInformation()
        settleRefreshTask?.cancel()
        settleRefreshTask = Task { [weak self] in
            let delaysMs: [UInt64] = [180, 320, 500] // 180ms, 500ms, 1000ms cumulative
            for delay in delaysMs {
                try? await Task.sleep(for: .milliseconds(delay))
                guard let self, !Task.isCancelled else { return }
                await self.updateSpaceInformation()
            }
        }
    }
    
    private func updateSpaceInformation() {
        let newFullscreenSpaces = Self.detectSpaces()
        
        if fullscreenSpaces != newFullscreenSpaces {
            fullscreenSpaces = newFullscreenSpaces
            spaceChangesContinuation?.yield(newFullscreenSpaces)
        }
        syncFullscreenWatchdog()
    }

    private func syncFullscreenWatchdog() {
        if !fullscreenSpaces.isEmpty {
            guard fullscreenWatchdogTask == nil else { return }
            fullscreenWatchdogTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(600))
                    guard let self, !Task.isCancelled else { return }
                    await self.updateSpaceInformation()
                    if await self.fullscreenSpaces.isEmpty {
                        return
                    }
                }
            }
        } else {
            fullscreenWatchdogTask?.cancel()
            fullscreenWatchdogTask = nil
        }
    }

    private nonisolated static func activeDisplayUUIDs() -> [String] {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return []
        }
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displayIDs, &displayCount) == .success else {
            return []
        }
        return displayIDs.prefix(Int(displayCount)).compactMap { displayID in
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID) else { return nil }
            return CFUUIDCreateString(nil, uuid.takeRetainedValue()) as String
        }
    }

    private nonisolated static func detectSpaces() -> [SpaceInfo] {
        guard let displaySpaces = CGSCopyManagedDisplaySpaces(_CGSMainConnectionID()) as? [NSDictionary] else {
            return []
        }
        
        var newSpaces: [SpaceInfo] = []
        
        for displayDict in displaySpaces {
            guard let currentSpaceDict = displayDict["Current Space"] as? [String: Any],
                  let spacesList = displayDict["Spaces"] as? [[String: Any]],
                  let displayID = displayDict["Display Identifier"] as? String else {
                continue
            }
            
            let activeSpaceID = currentSpaceDict["ManagedSpaceID"] as? Int ?? -1
            let activeSpace = spacesList.first(where: { ($0["ManagedSpaceID"] as? Int) == activeSpaceID }) ?? currentSpaceDict
            
            let tileLayoutManager = activeSpace["TileLayoutManager"] as? [String: Any]
            let spaceType = (activeSpace["type"] as? Int) ?? (currentSpaceDict["type"] as? Int)
            let isFullScreen: Bool
            if let spaceType {
                isFullScreen = (spaceType == 4)
            } else {
                isFullScreen = (tileLayoutManager != nil)
            }
            
            if isFullScreen {
                var runningApps: [String] = []
                
                if let pidVal = (activeSpace["pid"] as? Int32) ?? (currentSpaceDict["pid"] as? Int32),
                   let app = NSRunningApplication(processIdentifier: pidVal),
                   let bundleID = app.bundleIdentifier {
                    runningApps.append(bundleID)
                }
                
                if let tileManager = tileLayoutManager,
                   let tileWindows = tileManager["TileSpaces"] as? [[String: Any]] {
                    for tile in tileWindows {
                        if let windowPID = tile["pid"] as? Int32,
                           let app = NSRunningApplication(processIdentifier: windowPID),
                           let bundleID = app.bundleIdentifier,
                           !runningApps.contains(bundleID) {
                            runningApps.append(bundleID)
                        }
                    }
                }
                
                if displayID == "Main" {
                    let resolvedUUIDs = activeDisplayUUIDs()
                    if resolvedUUIDs.isEmpty {
                        newSpaces.append(SpaceInfo(runningApps: runningApps, screenUUID: displayID))
                    } else {
                        for uuid in resolvedUUIDs {
                            newSpaces.append(SpaceInfo(runningApps: runningApps, screenUUID: uuid))
                        }
                    }
                } else {
                    let space = SpaceInfo(
                        runningApps: runningApps,
                        screenUUID: displayID
                    )
                    newSpaces.append(space)
                }
            }
        }
        
        return newSpaces
    }
    
    // MARK: - Public API
    public func detectFullscreenApps(debug: Bool = false) -> [SpaceInfo] {
        return fullscreenSpaces
    }
    
    public func spaceChanges() -> AsyncStream<[SpaceInfo]> {
        AsyncStream { continuation in
            self.spaceChangesContinuation = continuation
            continuation.yield(self.fullscreenSpaces)
            
            continuation.onTermination = { @Sendable _ in
                Task { [weak self] in
                    await self?.clearContinuation()
                }
            }
        }
    }
    
    private func clearContinuation() {
        spaceChangesContinuation = nil
    }
    
    @MainActor
    public func screen(for space: SpaceInfo) -> NSScreen? {
        guard let uuid = space.screenUUID else { return nil }
        
        return NSScreen.screens.first { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            let id = CGDirectDisplayID(number.uint32Value)
            guard let screenUUID = CGDisplayCreateUUIDFromDisplayID(id) else { return false }
            let uuidString = CFUUIDCreateString(nil, screenUUID.takeRetainedValue()) as String
            return uuidString == uuid
        }
    }
}

// MARK: - Private CGS API Definitions
private typealias CGSConnectionID = Int32
@_silgen_name("CGSMainConnectionID") private func _CGSMainConnectionID() -> CGSConnectionID
@_silgen_name("CGSCopyManagedDisplaySpaces") private func CGSCopyManagedDisplaySpaces(_ cid: CGSConnectionID) -> CFArray

public enum MacroVisionKit {
    public typealias FullScreenMonitor = NotchPulse.FullScreenMonitor
}

// MARK: - FullscreenMediaDetector
@MainActor
final class FullscreenMediaDetector: ObservableObject {
    static let shared = FullscreenMediaDetector()
    
    @Published var fullscreenStatus: [String: Bool] = [:]
    
    private var monitorTask: Task<Void, Never>?
    private var lastSpaces: [FullScreenMonitor.SpaceInfo] = []
    private var cancellables = Set<AnyCancellable>()
    
    private init() {
        startMonitoring()
    }
    
    deinit {
        monitorTask?.cancel()
    }
    
    private func startMonitoring() {
        monitorTask = Task { @MainActor in
            let stream = await FullScreenMonitor.shared.spaceChanges()
            for await spaces in stream {
                self.lastSpaces = spaces
                self.updateStatus(with: spaces)
            }
        }

        Defaults.publisher(.hideNotchOption)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.updateStatus(with: self.lastSpaces)
            }
            .store(in: &cancellables)

        MusicManager.shared.$bundleIdentifier
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.updateStatus(with: self.lastSpaces)
            }
            .store(in: &cancellables)

        MusicManager.shared.$isPlaying
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.updateStatus(with: self.lastSpaces)
            }
            .store(in: &cancellables)
    }
    
    private func updateStatus(with spaces: [FullScreenMonitor.SpaceInfo]) {
        var newStatus: [String: Bool] = [:]
        
        for space in spaces {
            if let uuid = space.screenUUID {
                let shouldDetect: Bool
                switch Defaults[.hideNotchOption] {
                case .always:
                    shouldDetect = true
                case .nowPlayingOnly:
                    if let musicSourceBundle = MusicManager.shared.bundleIdentifier {
                        shouldDetect = space.runningApps.contains(musicSourceBundle)
                    } else {
                        shouldDetect = false
                    }
                case .never:
                    shouldDetect = false
                }
                newStatus[uuid] = shouldDetect
            }
        }
        
        if self.fullscreenStatus != newStatus {
            self.fullscreenStatus = newStatus
        }
    }

    func reevaluate() {
        self.updateStatus(with: self.lastSpaces)
        Task {
            await FullScreenMonitor.shared.refreshNow()
        }
    }
}

