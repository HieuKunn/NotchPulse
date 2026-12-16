import AppKit
import Combine
import Darwin
import Foundation

/// 100% dynamic macOS browser & host-app discovery via LaunchServices (`NSWorkspace`)
/// and live BSD process-tree inspection (`proc_pidinfo`). Zero hardcoded browser names or bundle IDs.
enum DynamicBrowserDiscovery {
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cachedBrowserBundleIDs: Set<String> = []
    private nonisolated(unsafe) static var lastCacheRefresh: TimeInterval = 0
    private static let cacheTTL: TimeInterval = 30.0

    /// Returns all web browser bundle IDs registered with macOS LaunchServices as `https://` handlers.
    static func installedBrowserBundleIDs() -> Set<String> {
        let now = ProcessInfo.processInfo.systemUptime
        cacheLock.lock()
        let cached = cachedBrowserBundleIDs
        let age = now - lastCacheRefresh
        cacheLock.unlock()

        if !cached.isEmpty && age < cacheTTL {
            return cached
        }

        guard let httpsURL = URL(string: "https://example.com") else { return cached }
        let appURLs = NSWorkspace.shared.urlsForApplications(toOpen: httpsURL)
        var discovered = Set<String>()
        for url in appURLs {
            if let bundleID = Bundle(url: url)?.bundleIdentifier, !bundleID.isEmpty {
                discovered.insert(bundleID)
            }
        }

        cacheLock.lock()
        cachedBrowserBundleIDs = discovered
        lastCacheRefresh = now
        cacheLock.unlock()
        return discovered
    }

    /// Returns the user's current default macOS web browser bundle ID dynamically.
    static func defaultBrowserBundleID() -> String? {
        guard let httpsURL = URL(string: "https://example.com"),
              let appURL = NSWorkspace.shared.urlForApplication(toOpen: httpsURL) else {
            return nil
        }
        return Bundle(url: appURL)?.bundleIdentifier
    }

    /// Returns true if `bundleID` belongs to any installed macOS web browser (or a WebKit helper process).
    static func isWebBrowser(_ bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        if bundleID.hasPrefix("com.apple.WebKit") {
            return true
        }
        return installedBrowserBundleIDs().contains(bundleID)
    }

    /// Walks up the BSD process tree from `pid` to locate the owning GUI `NSRunningApplication`.
    private static func owningApplicationBundleID(forProcessIdentifier pid: Int32) -> String? {
        var currentPID = pid
        var visited = Set<Int32>()
        while currentPID > 1 && visited.insert(currentPID).inserted {
            if let app = NSRunningApplication(processIdentifier: currentPID),
               let bundleID = app.bundleIdentifier,
               !bundleID.isEmpty,
               !isHelperBundleID(bundleID) {
                return bundleID
            }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
            let res = proc_pidinfo(currentPID, PROC_PIDTBSDINFO, 0, &info, size)
            guard res == size else { break }
            let parentPID = Int32(info.pbi_ppid)
            if parentPID == currentPID { break }
            currentPID = parentPID
        }
        return nil
    }

    private static func isHelperBundleID(_ bundleID: String) -> Bool {
        bundleID.hasPrefix("com.apple.WebKit")
            || bundleID.hasSuffix(".Helper")
            || bundleID.hasSuffix(".GPU")
            || bundleID.hasSuffix(".WebContent")
    }

    /// Resolves the true host application bundle ID dynamically from Apple MediaRemote metadata,
    /// the live BSD process tree, and LaunchServices — with zero hardcoded app or browser lists.
    static func resolveHostApplicationBundleID(
        processIdentifier: Int32?,
        parentBundle: String?,
        rawBundle: String?,
        previousBundle: String?
    ) -> String? {
        if let parent = parentBundle?.trimmingCharacters(in: .whitespacesAndNewlines), !parent.isEmpty {
            return parent
        }

        let trimmedRaw = rawBundle?.trimmingCharacters(in: .whitespacesAndNewlines)

        // If rawBundle is already a real launchable app (not a WebKit/XPC helper), use it directly.
        if let trimmedRaw, !trimmedRaw.isEmpty, !isHelperBundleID(trimmedRaw) {
            return trimmedRaw
        }

        // 1. Walk the live macOS process tree from MediaRemote's PID to find the parent .app.
        if let pid = processIdentifier, pid > 1,
           let parentAppBundle = owningApplicationBundleID(forProcessIdentifier: pid) {
            return parentAppBundle
        }

        // 2. Preserve the previous known host bundle ID if that app is still running.
        if let prev = previousBundle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !prev.isEmpty, !isHelperBundleID(prev),
           !NSRunningApplication.runningApplications(withBundleIdentifier: prev).isEmpty {
            return prev
        }

        // 3. For a WebKit helper whose XPC parent is launchd, dynamically match a running macOS browser.
        if let trimmedRaw, trimmedRaw.hasPrefix("com.apple.WebKit") {
            let browsers = installedBrowserBundleIDs()
            if let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
               browsers.contains(frontmost) {
                return frontmost
            }
            if let runningBrowser = NSWorkspace.shared.runningApplications.first(where: {
                guard let id = $0.bundleIdentifier else { return false }
                return browsers.contains(id)
            })?.bundleIdentifier {
                return runningBrowser
            }
        }

        return trimmedRaw?.isEmpty == false ? trimmedRaw : nil
    }
}

final class NowPlayingController: ObservableObject, MediaControllerProtocol {
    func updatePlaybackInfo() async {
        if let paths = Self.getAdapterPaths() {
            await fetchInitialNowPlayingInfo(paths: paths)
        }
        await fetchFavoriteStateIfSupported()
    }

    // MARK: - Properties
    @Published private(set) var playbackState: PlaybackState = .init(
        bundleIdentifier: "com.apple.Music"
    )



    var playbackStatePublisher: AnyPublisher<PlaybackState, Never> {
        $playbackState.eraseToAnyPublisher()
    }

    var supportsVolumeControl: Bool {
        let bundleID = playbackState.bundleIdentifier
        return bundleID == "com.apple.Music" || bundleID == "com.spotify.client" || !bundleID.isEmpty
    }

    var supportsFavorite: Bool {
        let bundleID = getEffectiveBundleID()
        return bundleID == "com.apple.Music"
    }

    func setFavorite(_ favorite: Bool) async {
        let bundleID = getEffectiveBundleID()
        if bundleID == "com.apple.Music" {
            let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
            if !runningApps.isEmpty {
                let script = """
                tell application "Music"
                    try
                        set favorited of current track to \(favorite ? "true" : "false")
                    end try
                end tell
                """
                try? await AppleScriptHelper.executeVoid(script)
            }
        }
        
        // Update the favorite state locally and fetch updated info
        try? await Task.sleep(for: .milliseconds(150))
        await updatePlaybackInfo()
    }

    private var process: Process?
    private var pipeHandler: JSONLinesPipeHandler?
    private var setupObserverTask: Task<Void, Never>?
    private var streamTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
    private var artworkRetryTask: Task<Void, Never>?
    private var emptyStreamVerificationTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var screenWakeObserver: NSObjectProtocol?

    // MARK: - Initialization
    init?() {
        guard Self.getAdapterPaths() != nil else { return nil }

        // Auto-reconnect adapter whenever Mac or display wakes from sleep
        let reconnectOnWake: (Notification) -> Void = { [weak self] _ in
            self?.wakeTask?.cancel()
            self?.wakeTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self = self else { return }
                await self.setupNowPlayingObserver()
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main,
            using: reconnectOnWake
        )
        screenWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main,
            using: reconnectOnWake
        )

        setupObserverTask = Task { [weak self] in
            await self?.setupNowPlayingObserver()
        }
    }

    deinit {
        setupObserverTask?.cancel()
        streamTask?.cancel()
        wakeTask?.cancel()
        artworkRetryTask?.cancel()
        emptyStreamVerificationTask?.cancel()
        
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            wakeObserver = nil
        }
        if let observer = screenWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            screenWakeObserver = nil
        }

        if let pipeHandler = self.pipeHandler {
            Task { await pipeHandler.close() }
        }
        
        terminateProcessSafely(self.process)
        self.process = nil
        self.pipeHandler = nil
    }

    private func terminateProcessSafely(_ proc: Process?) {
        guard let proc = proc, proc.isRunning else { return }
        let pid = proc.processIdentifier
        proc.interrupt()
        proc.terminate()
        if pid > 0 {
            kill(pid, SIGKILL)
        }
    }

    // MARK: - Helper
    private func getEffectiveBundleID() -> String {
        return playbackState.bundleIdentifier
    }

    // MARK: - Media Key Fallback
    public static func postMediaKeyEvent(for command: Int) {
        let keyType: Int32?
        switch command {
        case 0, 1, 2:
            keyType = 16 // NX_KEYTYPE_PLAY
        case 4:
            keyType = 17 // NX_KEYTYPE_NEXT
        case 5:
            keyType = 18 // NX_KEYTYPE_PREVIOUS
        default:
            keyType = nil
        }
        guard let key = keyType else { return }

        func sendKey(down: Bool) {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let data1 = Int((key << 16) | (down ? 0xa00 : 0xb00))
            let ev = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            )
            ev?.cgEvent?.post(tap: .cghidEventTap)
        }
        sendKey(down: true)
        sendKey(down: false)
    }

    // MARK: - Adapter Command Execution
    
    /// Resolve path to bundled or local mediaremote-adapter.pl and MediaRemoteAdapter.framework
    public static func getAdapterPaths() -> (script: String, framework: String)? {
        var scriptPath = Bundle.main.url(forResource: "mediaremote-adapter", withExtension: "pl")?.path
            ?? Bundle.main.resourcePath.map({ $0 + "/mediaremote-adapter.pl" })
        var frameworkPath = Bundle.main.privateFrameworksPath?.appending("/MediaRemoteAdapter.framework")
            ?? Bundle.main.resourcePath.map({ $0 + "/../Frameworks/MediaRemoteAdapter.framework" })
        
        let fm = FileManager.default
        
        let devRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("mediaremote-adapter", isDirectory: true)

        if scriptPath == nil || !fm.fileExists(atPath: scriptPath!) {
            let candidates = [
                Bundle.main.bundleURL.appendingPathComponent("mediaremote-adapter/mediaremote-adapter.pl").path,
                Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("mediaremote-adapter/mediaremote-adapter.pl").path,
                Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("mediaremote-adapter/mediaremote-adapter.pl").path,
                Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("mediaremote-adapter/mediaremote-adapter.pl").path,
                devRoot.appendingPathComponent("mediaremote-adapter.pl").path
            ]
            for c in candidates where fm.fileExists(atPath: c) {
                scriptPath = c
                break
            }
        }
        
        if frameworkPath == nil || !fm.fileExists(atPath: frameworkPath!) {
            let candidates = [
                Bundle.main.bundleURL.appendingPathComponent("mediaremote-adapter/MediaRemoteAdapter.framework").path,
                Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("mediaremote-adapter/MediaRemoteAdapter.framework").path,
                Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("mediaremote-adapter/MediaRemoteAdapter.framework").path,
                Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("mediaremote-adapter/MediaRemoteAdapter.framework").path,
                devRoot.appendingPathComponent("MediaRemoteAdapter.framework").path
            ]
            for c in candidates where fm.fileExists(atPath: c) {
                frameworkPath = c
                break
            }
        }
        
        guard let s = scriptPath, let f = frameworkPath,
              fm.fileExists(atPath: s),
              fm.fileExists(atPath: f) else {
            return nil
        }
        return (s, f)
    }

    /// Dispatches a command to the mediaremote adapter perl process (running with necessary Mach connection)
    @discardableResult
    public static func sendUniversalCommand(_ command: String, arg: String? = nil) async -> Bool {
        guard let paths = getAdapterPaths() else {
            NSLog("NowPlayingController: Cannot send command \(command), adapter paths not found")
            return false
        }
        return await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            var args = [paths.script, paths.framework, command]
            if let arg = arg {
                args.append(arg)
            }
            proc.arguments = args
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            do {
                try proc.run()
                proc.waitUntilExit()
                return proc.terminationStatus == 0
            } catch {
                NSLog("NowPlayingController: Failed to run adapter command \(command): \(error)")
                return false
            }
        }.value
    }

    // MARK: - Protocol Implementation (100% Apple System Media / MediaRemote)
    private func executeStandardMediaCommand(commandId: Int) async {
        // 1. Unified Apple System MediaRemote bridge — automatically controls EVERY app & web browser
        // registered with macOS Now Playing without hardcoded browser lists or DOM scripting.
        if await Self.sendUniversalCommand("send", arg: "\(commandId)") {
            return
        }

        // 2. System media key event fallback
        Self.postMediaKeyEvent(for: commandId)
    }

    func play() async {
        await executeStandardMediaCommand(commandId: 0)
    }

    func pause() async {
        await executeStandardMediaCommand(commandId: 1)
    }

    func togglePlay() async {
        await executeStandardMediaCommand(commandId: 2)
    }

    func nextTrack() async {
        await executeStandardMediaCommand(commandId: 4)
    }

    func previousTrack() async {
        await executeStandardMediaCommand(commandId: 5)
    }

    func seek(to time: Double) async {
        let micros = Int64(time * 1_000_000)
        _ = await Self.sendUniversalCommand("seek", arg: "\(micros)")
    }

    func isActive() -> Bool {
        return true
    }
    
    func toggleShuffle() async {
        let isShuffled = playbackState.isShuffled
        let targetShuffleMode = isShuffled ? "1" : "3"
        if await Self.sendUniversalCommand("shuffle", arg: targetShuffleMode) {
            playbackState.isShuffled.toggle()
            return
        }
        playbackState.isShuffled.toggle()
    }
    
    func toggleRepeat() async {
        let nextMode: RepeatMode
        let adapterRepeatMode: String
        switch playbackState.repeatMode {
        case .off:
            nextMode = .all
            adapterRepeatMode = "3"
        case .all:
            nextMode = .one
            adapterRepeatMode = "2"
        case .one:
            nextMode = .off
            adapterRepeatMode = "1"
        }
        if await Self.sendUniversalCommand("repeat", arg: adapterRepeatMode) {
            playbackState.repeatMode = nextMode
            return
        }
        playbackState.repeatMode = nextMode
    }
    
    func setVolume(_ level: Double) async {
        // MusicManager.setVolume already writes to VolumeManager.shared on MainActor; update local state only.
        playbackState.volume = max(0.0, min(1.0, level))
    }
    
    // MARK: - Setup Methods
    private func setupNowPlayingObserver() async {
        guard !Task.isCancelled else { return }
        streamTask?.cancel()
        streamTask = nil
        if let oldPipe = self.pipeHandler {
            await oldPipe.close()
            self.pipeHandler = nil
        }
        if let oldProc = self.process {
            terminateProcessSafely(oldProc)
            self.process = nil
        }
        guard !Task.isCancelled else { return }

        let process = Process()
        guard let paths = Self.getAdapterPaths() else {
            NSLog("NowPlayingController: Could not find mediaremote-adapter.pl script or framework path")
            return
        }

        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        // Coalesce 10-20ms multi-event bursts emitted by WebKit/MediaRemote on Play/Pause
        // into one clean atomic state while using --micros for exact sub-millisecond timestamps.
        process.arguments = [paths.script, paths.framework, "stream", "--no-diff", "--debounce=60", "--micros"]
        
        let pipeHandler = JSONLinesPipeHandler()
        process.standardOutput = await pipeHandler.getPipe()
        
        self.process = process
        self.pipeHandler = pipeHandler

        // Immediately fetch the current active playback state on startup/update without waiting for a track change event
        await fetchInitialNowPlayingInfo(paths: paths)

        do {
            try process.run()
            streamTask = Task { [weak self] in
                await self?.processJSONStream()
            }
        } catch {
            NSLog("NowPlayingController: Failed to launch mediaremote-adapter.pl: \(error)")
        }
    }

    private enum SnapshotResult {
        case update(NowPlayingUpdate)
        case empty
        case failed
    }

    private func readNowPlayingInfo(paths: (script: String, framework: String)) async -> SnapshotResult {
        await Task.detached(priority: .userInitiated) { () -> SnapshotResult in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            proc.arguments = [paths.script, paths.framework, "get", "--micros"]
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = Pipe()
            do {
                try proc.run()
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0 else { return .failed }
                let trimmed = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                // `mediaremote-adapter.pl get` outputs literal `null` (or `{}` / empty)
                // when Apple MediaRemote has no active media session at all.
                if trimmed.isEmpty || trimmed == "null" || trimmed == "{}" {
                    return .empty
                }
                let payload = try JSONDecoder().decode(NowPlayingPayload.self, from: data)
                if Self.isEmpty(payload) {
                    return .empty
                }
                return .update(NowPlayingUpdate(payload: payload, diff: false))
            } catch {
                NSLog("NowPlayingController: Failed to fetch initial now playing info: \(error)")
                return .failed
            }
        }.value
    }

    private func clearPlaybackStateIfUnlocked() async {
        guard !LockScreenWakeObserver.isSessionLocked else { return }
        artworkRetryTask?.cancel()
        artworkRetryTask = nil
        await MainActor.run {
            guard !self.playbackState.title.isEmpty
                    || !self.playbackState.bundleIdentifier.isEmpty
                    || self.playbackState.artwork != nil
                    || self.playbackState.isPlaying else { return }
            var stopped = PlaybackState(bundleIdentifier: "")
            stopped.playbackRate = 0
            stopped.isPlaying = false
            self.playbackState = stopped
        }
    }

    private func fetchInitialNowPlayingInfo(paths: (script: String, framework: String)) async {
        switch await readNowPlayingInfo(paths: paths) {
        case .update(let update):
            await handleAdapterUpdate(update, fromSnapshot: true)
        case .empty:
            await clearPlaybackStateIfUnlocked()
        case .failed:
            break
        }
    }

    private static func isEmpty(_ payload: NowPlayingPayload) -> Bool {
        (payload.title == nil || payload.title?.isEmpty == true) &&
            (payload.artist == nil || payload.artist?.isEmpty == true) &&
            (payload.album == nil || payload.album?.isEmpty == true) &&
            payload.playing == nil &&
            payload.bundleIdentifier == nil &&
            payload.parentApplicationBundleIdentifier == nil &&
            payload.resolvedElapsedTime == nil
    }

    private func scheduleArtworkRetry() {
        artworkRetryTask?.cancel()
        artworkRetryTask = Task { [weak self] in
            // Fast retries at 150ms, 400ms, and 800ms to immediately grab decoded artwork from adapter
            for delay in [150, 250, 400] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, let self = self else { return }
                if self.playbackState.artwork == nil, let paths = Self.getAdapterPaths() {
                    await self.fetchInitialNowPlayingInfo(paths: paths)
                } else {
                    break
                }
            }
        }
    }

    // MARK: - Async Stream Processing
    private func processJSONStream() async {
        guard let pipeHandler = self.pipeHandler else { return }
        
        await pipeHandler.readJSONLines(as: NowPlayingUpdate.self) { [weak self] update in
            await self?.handleAdapterUpdate(update)
        }
        
        // Auto-reconnect if process exited unexpectedly
        if !Task.isCancelled && self.process != nil {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled && self.process != nil else { return }
            await self.setupNowPlayingObserver()
        }
    }

    // MARK: - Update Methods
    private func handleAdapterUpdate(_ update: NowPlayingUpdate, fromSnapshot: Bool = false) async {
        let payload = update.payload
        let diff = update.diff ?? false
        let receivedAt = Date()

        // Guard against initial empty payload handshake from mediaremote-adapter stream:
        // {"type":"data","diff":false,"payload":{}}
        if Self.isEmpty(payload) {
            guard !fromSnapshot, !diff, !playbackState.title.isEmpty else { return }
            emptyStreamVerificationTask?.cancel()
            emptyStreamVerificationTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled, let self,
                      let paths = Self.getAdapterPaths() else { return }
                let confirmation = await self.readNowPlayingInfo(paths: paths)
                guard !Task.isCancelled else { return }
                switch confirmation {
                case .update(let update):
                    await self.handleAdapterUpdate(update, fromSnapshot: true)
                case .empty:
                    await self.clearPlaybackStateIfUnlocked()
                case .failed:
                    break
                }
            }
            return
        }

        emptyStreamVerificationTask?.cancel()
        emptyStreamVerificationTask = nil

        let newTitle = payload.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isTitleGiven = (newTitle != nil && !newTitle!.isEmpty)
        let newBundle = DynamicBrowserDiscovery.resolveHostApplicationBundleID(
            processIdentifier: payload.processIdentifier,
            parentBundle: payload.parentApplicationBundleIdentifier,
            rawBundle: payload.bundleIdentifier,
            previousBundle: self.playbackState.bundleIdentifier
        )
        let bundleChanged = (newBundle != nil && !newBundle!.isEmpty && newBundle != self.playbackState.bundleIdentifier)
        let titleHasChanged = isTitleGiven && (newTitle != self.playbackState.title)
        let trackOrAppChanged = titleHasChanged || bundleChanged

        var newPlaybackState = PlaybackState(bundleIdentifier: playbackState.bundleIdentifier)
        if let newBundle = newBundle, !newBundle.isEmpty {
            newPlaybackState.bundleIdentifier = newBundle
        } else if diff || !titleHasChanged {
            newPlaybackState.bundleIdentifier = self.playbackState.bundleIdentifier
        } else {
            newPlaybackState.bundleIdentifier = ""
        }

        if isTitleGiven {
            newPlaybackState.title = newTitle!
        } else if diff && !bundleChanged {
            newPlaybackState.title = self.playbackState.title
        } else {
            newPlaybackState.title = ""
        }
        
        let newArtist = payload.artist?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let newArtist = newArtist, !newArtist.isEmpty {
            newPlaybackState.artist = newArtist
        } else if diff && !titleHasChanged && !bundleChanged {
            newPlaybackState.artist = self.playbackState.artist
        } else {
            newPlaybackState.artist = ""
        }
        
        let newAlbum = payload.album?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let newAlbum = newAlbum, !newAlbum.isEmpty {
            newPlaybackState.album = newAlbum
        } else if diff && !titleHasChanged && !bundleChanged {
            newPlaybackState.album = self.playbackState.album
        } else {
            newPlaybackState.album = ""
        }
        
        if let dur = payload.resolvedDuration, dur > 0 {
            newPlaybackState.duration = dur
        } else if !titleHasChanged && !bundleChanged && self.playbackState.duration > 0 {
            newPlaybackState.duration = self.playbackState.duration
        } else {
            newPlaybackState.duration = 0
        }
        
        let isLocked = LockScreenWakeObserver.isSessionLocked
        if let playing = payload.playing {
            newPlaybackState.isPlaying = playing
        } else {
            newPlaybackState.isPlaying = (diff || isLocked || !titleHasChanged) ? self.playbackState.isPlaying : false
        }

        if newPlaybackState.isPlaying {
            if let reportedRate = payload.playbackRate, reportedRate > 0 {
                newPlaybackState.playbackRate = reportedRate
            } else if self.playbackState.isPlaying, self.playbackState.playbackRate > 0 {
                newPlaybackState.playbackRate = self.playbackState.playbackRate
            } else {
                // A resume notification commonly omits playbackRate. Never carry
                // the paused rate (0) into a playing state or the timeline freezes.
                newPlaybackState.playbackRate = 1
            }
        } else {
            newPlaybackState.playbackRate = 0
        }

        let previousElapsed: Double = {
            let previousTimestamp = self.playbackState.lastUpdated
            let canAdvance = self.playbackState.isPlaying
                && self.playbackState.playbackRate > 0
                && previousTimestamp != .distantPast
            let elapsedSinceUpdate = canAdvance
                ? max(0, receivedAt.timeIntervalSince(previousTimestamp))
                : 0
            let estimated = self.playbackState.currentTime
                + (self.playbackState.playbackRate * elapsedSinceUpdate)
            return newPlaybackState.duration > 0
                ? min(max(0, estimated), newPlaybackState.duration)
                : max(0, estimated)
        }()

        // Guard against stale `elapsedTime` emitted by WebKit/MediaRemote at the exact instant of Pause
        // (MediaRemote first fires `playing=false` while `playbackRate` is still `> 0` and `elapsedTime` is still
        // the old pre-pause anchor or `0`, then 10–60ms later flushes `playbackRate=0` with the real paused position).
        var usedSourceElapsedTime = false
        if let elapsedTime = payload.resolvedElapsedTime {
            let isStalePauseAnchor = !trackOrAppChanged
                && !newPlaybackState.isPlaying
                && (((payload.playbackRate ?? 0) > 0 && previousElapsed > 0)
                    || (elapsedTime == 0 && previousElapsed > 1.0))
            if isStalePauseAnchor {
                newPlaybackState.currentTime = previousElapsed
            } else {
                newPlaybackState.currentTime = elapsedTime
                usedSourceElapsedTime = true
            }
        } else if !titleHasChanged && !bundleChanged {
            newPlaybackState.currentTime = previousElapsed
        } else {
            newPlaybackState.currentTime = 0
        }
        
        if let shuffleMode = payload.shuffleMode {
            newPlaybackState.isShuffled = shuffleMode != 1
        } else if diff || (!titleHasChanged && !bundleChanged) {
            newPlaybackState.isShuffled = self.playbackState.isShuffled
        } else {
            newPlaybackState.isShuffled = false
        }

        if let repeatModeValue = payload.repeatMode {
            newPlaybackState.repeatMode = RepeatMode(rawValue: repeatModeValue) ?? .off
        } else if diff || (!titleHasChanged && !bundleChanged) {
            newPlaybackState.repeatMode = self.playbackState.repeatMode
        } else {
            newPlaybackState.repeatMode = .off
        }

        if let artworkDataString = payload.artworkData, !artworkDataString.isEmpty {
            artworkRetryTask?.cancel()
            artworkRetryTask = nil
            newPlaybackState.artwork = Data(
                base64Encoded: artworkDataString.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        } else if !trackOrAppChanged && self.playbackState.artwork != nil {
            newPlaybackState.artwork = self.playbackState.artwork
        } else {
            newPlaybackState.artwork = nil
            if !Self.isEmpty(payload) && !newPlaybackState.title.isEmpty {
                scheduleArtworkRetry()
            }
        }

        if usedSourceElapsedTime,
           let date = payload.resolvedTimestampDate {
            newPlaybackState.lastUpdated = date
        } else {
            // currentTime was either synthesized for this event or has no source
            // timestamp, so anchor it to receipt time as one atomic time base.
            newPlaybackState.lastUpdated = receivedAt
        }
        
        newPlaybackState.volume = payload.volume ?? (diff || (!titleHasChanged && !bundleChanged) ? self.playbackState.volume : 0.5)
        
        await MainActor.run {
            self.playbackState = newPlaybackState
        }
        
        // Fetch favorite state for supported apps asynchronously
        // await fetchFavoriteStateIfSupported()
    }
    
     private func fetchFavoriteStateIfSupported() async {
         let bundleID = playbackState.bundleIdentifier
        
         if bundleID == "com.apple.Music" {
             let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
             guard !runningApps.isEmpty else { return }
             
             let script = """
             tell application "Music"
                 try
                     return favorited of current track
                 on error
                     return false
                 end try
             end tell
             """
             if let result = try? await AppleScriptHelper.execute(script) {
                 await MainActor.run {
                     var updated = self.playbackState
                     updated.isFavorite = result.booleanValue
                     self.playbackState = updated
                 }
             }
         }
     }
    
}

struct NowPlayingUpdate: Codable {
    let payload: NowPlayingPayload
    let diff: Bool?
}

struct NowPlayingPayload: Codable {
    let title: String?
    let artist: String?
    let album: String?
    let duration: Double?
    let durationMicros: Double?
    let elapsedTime: Double?
    let elapsedTimeMicros: Double?
    let shuffleMode: Int?
    let repeatMode: Int?
    let artworkData: String?
    let timestamp: String?
    let timestampEpochMicros: Double?
    let playbackRate: Double?
    let playing: Bool?
    let parentApplicationBundleIdentifier: String?
    let bundleIdentifier: String?
    let processIdentifier: Int32?
    let volume: Double?

    var resolvedDuration: Double? {
        if let micros = durationMicros { return micros / 1_000_000.0 }
        return duration
    }

    var resolvedElapsedTime: Double? {
        if let micros = elapsedTimeMicros { return micros / 1_000_000.0 }
        return elapsedTime
    }

    var resolvedTimestampDate: Date? {
        if let micros = timestampEpochMicros, micros > 0 {
            return Date(timeIntervalSince1970: micros / 1_000_000.0)
        }
        if let dateString = timestamp {
            return ISO8601DateFormatter().date(from: dateString)
        }
        return nil
    }
}

actor JSONLinesPipeHandler {
    private let pipe: Pipe
    private let fileHandle: FileHandle
    private var buffer = Data()
    private var pendingContinuation: CheckedContinuation<Data, Never>?
    private var isClosed = false
    
    init() {
        self.pipe = Pipe()
        self.fileHandle = pipe.fileHandleForReading
    }
    
    func getPipe() -> Pipe {
        return pipe
    }
    
    func readJSONLines<T: Decodable>(as type: T.Type, onLine: @escaping (T) async -> Void) async {
        await self.processLines(as: type) { decodedObject in
            await onLine(decodedObject)
        }
    }
    
    private func processLines<T: Decodable>(as type: T.Type, onLine: @escaping (T) async -> Void) async {
        let newlineByte = UInt8(ascii: "\n")
        while !isClosed {
            let data = await readData()
            guard !data.isEmpty else { break }
            
            // Buffer raw bytes and split strictly on 0x0A (`\n`) BEFORE decoding UTF-8/JSON.
            // WebKit browsers (e.g. Search Browser via `com.apple.WebKit.GPU`) emit 400KB+ uncompressed
            // TIFF `artworkData` across 25+ 16KB pipe chunks; decoding chunk-by-chunk as UTF-8 dropped
            // chunks whenever a 16KB boundary split a multi-byte Vietnamese character.
            buffer.append(data)
            
            while let newlineIndex = buffer.firstIndex(of: newlineByte) {
                let lineData = Data(buffer[..<newlineIndex])
                buffer.removeSubrange(...newlineIndex)
                
                if !lineData.isEmpty {
                    await processJSONLine(lineData, as: type, onLine: onLine)
                }
            }
            
            // Safety cap (32 MB) large enough for high-resolution uncompressed WebKit TIFF artwork payloads
            if buffer.count > 32_000_000 {
                buffer.removeAll(keepingCapacity: false)
            }
        }
    }
    
    private func processJSONLine<T: Decodable>(_ lineData: Data, as type: T.Type, onLine: @escaping (T) async -> Void) async {
        do {
            let decodedObject = try JSONDecoder().decode(T.self, from: lineData)
            await onLine(decodedObject)
        } catch {
            // Ignore lines that can't be decoded
        }
    }
    
    private func resumePending(with data: Data) {
        guard let cont = pendingContinuation else { return }
        pendingContinuation = nil
        fileHandle.readabilityHandler = nil
        cont.resume(returning: data)
    }
    
    private func readData() async -> Data {
        if isClosed {
            return Data()
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Data, Never>) in
            if self.isClosed {
                continuation.resume(returning: Data())
                return
            }
            self.pendingContinuation = continuation
            self.fileHandle.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                handle.readabilityHandler = nil
                guard let self else {
                    continuation.resume(returning: data)
                    return
                }
                Task {
                    await self.resumePending(with: data)
                }
            }
        }
    }
    
    func close() async {
        isClosed = true
        fileHandle.readabilityHandler = nil
        if let cont = pendingContinuation {
            pendingContinuation = nil
            cont.resume(returning: Data())
        }
        try? fileHandle.close()
        try? pipe.fileHandleForWriting.close()
    }
}
