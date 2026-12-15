import Foundation
import CoreGraphics
import Observation

@Observable
@MainActor
final class NotchPulseFaceUnlockCoordinator {
    static let shared = NotchPulseFaceUnlockCoordinator(pocController: NotchPulsePOCController.shared)
    
    private let pocController: NotchPulsePOCController
    let lockMonitor = NotchPulseLockMonitor()
    let camera = NotchPulseCamera()
    let pipeline = NotchPulseFaceRecognitionPipeline()

    /// Persisted via NotchPulseFaceIDSettings. Setting to false cancels any in-flight scan and disarms the overlay immediately.
    var isEnabled: Bool {
        didSet {
            NotchPulseFaceIDSettings.shared.isFaceUnlockEnabled = isEnabled
            if !isEnabled { disarmOverlay() }
        }
    }

    /// Kept independent from Face Lab's own `threshold` so tuning the debug tool never silently changes the real unlock gate.
    var matchThreshold: Float {
        didSet { NotchPulseFaceIDSettings.shared.matchThreshold = matchThreshold }
    }
    /// Shares its setting with FaceIDOverlayController's scanning timeout, so the background loop stops in step with the UI collapsing.
    private var scanWindowDuration: TimeInterval {
        TimeInterval(NotchPulseFaceIDSettings.shared.faceDetectionSeconds)
    }
    /// Requires several consecutive below-threshold frames so a single bad-angle read doesn't trigger premature failure (aligned with Glance).
    private let wrongFaceStreakThreshold = 8
    /// Every scan cold-starts the camera; frames before auto-exposure settles are discarded so an underexposed warm-up (dim
    /// room, e.g. opening the lid in the morning) can't burn the wrong-face streak in under a second.
    private let cameraWarmUpFloor: Duration = .milliseconds(200)
    private let cameraWarmUpCeiling: Duration = .milliseconds(1200)

    private(set) var statusMessage = "Idle"
    private(set) var lastOutcome: String?

    private var hasArmedForCurrentLock = false
    /// One-shot per lock session — an auto-retry that could itself auto-retry would loop the camera for the whole lock session.
    private var hasAutoRetriedForCurrentLock = false
    private var scanTask: Task<Void, Never>?
    private var evaluateTask: Task<Void, Never>?
    private var lastWakeTimestamp: ContinuousClock.Instant?
    /// Retains wake trigger classification for 2.5s across deep sleep / WindowServer lock delay.
    private var isRecentlyWoken: Bool {
        guard let lastWakeTimestamp else { return false }
        return ContinuousClock.now - lastWakeTimestamp < .seconds(2.5)
    }
    /// Bumped by every `startScanCycle()`; a cycle bails once superseded (see `runScanCycle(generation:)`).
    private var scanGeneration = 0
    /// When the last wake scan was armed — collapses a single wake burst into a single arm.
    private var lastWakeArmedAt: ContinuousClock.Instant?
    /// One lid-open fires several wake signals within a couple of seconds of each other; anything in this window counts as the same wake.
    private let rearmDebounce: Duration = .seconds(2)
    /// Held separately from `scanTask` since it's scheduled from inside the scan task it follows — reusing `scanTask` would self-cancel it.
    private var autoRetryTask: Task<Void, Never>?
    /// Gap between headless auto-retries, just to keep the camera from restarting in a tight loop.
    private let headlessRetryDelay: Duration = .seconds(1)

    /// When off, no notch/pill presence at all — every overlay call in this file is conditioned on this rather than just skipping the video.
    private var showsUI: Bool { NotchPulseFaceIDSettings.shared.showUnlockAnimation }

    /// Reads the space key on the lock screen for the "On space" trigger; only runs while locked + opted in.
    private let spaceKeyMonitor = NotchPulseSpaceKeyMonitor()

    init(pocController: NotchPulsePOCController) {
        self.pocController = pocController
        self.isEnabled = NotchPulseFaceIDSettings.shared.isFaceUnlockEnabled
        self.matchThreshold = NotchPulseFaceIDSettings.shared.matchThreshold
        spaceKeyMonitor.onSpaceKeyDown = { [weak self] in self?.handleSpaceKeyPress() }
        observeLockAndWakeEvents()
        
        Task { @MainActor [weak self] in
            if NotchPulseLockMonitor.isScreenActuallyLocked() {
                await self?.evaluateTrigger()
            }
        }
    }

    /// Re-subscribes on every change — `withObservationTracking` only fires once per registration.
    private func observeLockAndWakeEvents() {
        withObservationTracking {
            _ = lockMonitor.isScreenLocked
            _ = lockMonitor.wakeEventCount
            _ = lockMonitor.isSleeping
            // Also tracked so screensaver-stop and display-only wakes still wake this up.
            _ = lockMonitor.eventCount
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observeLockAndWakeEvents()
                if self.lockMonitor.lastEvent == .wake {
                    self.lastWakeTimestamp = .now
                }
                self.evaluateTask?.cancel()
                self.evaluateTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    // Fast-path: if CGSession already confirms screen lock, arm immediately without artificial 300ms lag.
                    if !NotchPulseLockMonitor.isScreenActuallyLocked(bypassCache: true) {
                        try? await Task.sleep(nanoseconds: 180_000_000)
                    }
                    guard !Task.isCancelled else { return }
                    await self.evaluateTrigger()
                }
            }
        }
    }

    private func evaluateTrigger() async {
        var isLocked = NotchPulseLockMonitor.isScreenActuallyLocked()
        let isWake = isRecentlyWoken || lockMonitor.lastEvent == .wake
        if !isLocked && isWake {
            // Progressive verification on wake: WindowServer can take 300-800ms after deep sleep
            // to update CGSSessionScreenIsLocked in CGSessionCopyCurrentDictionary.
            for delayMs in [150, 300, 450] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled else { return }
                if NotchPulseLockMonitor.isScreenActuallyLocked() {
                    isLocked = true
                    break
                }
            }
        }
        guard isLocked else {
            hasArmedForCurrentLock = false
            hasAutoRetriedForCurrentLock = false
            disarmOverlay()
            return
        }
        guard !lockMonitor.isSleeping else { return }

        // `.wake` (sleep, display sleep, or screensaver stopping) is an explicit "let me back in," so clear the one-shot guard.
        // `isWithinRecentWakeBurst` keeps the several wake signals from one lid-open from each re-arming and fighting over the camera.
        if isWake, !isWithinRecentWakeBurst {
            hasArmedForCurrentLock = false
        }

        // Runs before the hasArmedForCurrentLock guard — the space monitor's lifetime is tied to "locked + opted in," not to whether a scan already ran.
        updateSpaceMonitor()

        guard isEnabled, !hasArmedForCurrentLock else { return }
        let effectiveEvent: LockEventKind? = isWake ? .wake : lockMonitor.lastEvent
        guard let signal = requiredTrigger(for: effectiveEvent) else { return }

        // A pinned display that isn't connected bails entirely rather than showing up elsewhere; "Main display" (nil) always resolves.
        guard NotchGeometry.preferredScreen() != nil else { return }

        if !NotchPulseVault.isSessionUnlocked {
            _ = NotchPulseVault.ensureSessionKey()
        }
        guard NotchPulseVault.isSessionUnlocked else {
            statusMessage = "Face unlock is on, but the session is locked — authenticate once from Password settings first."
            return
        }
        guard NotchPulseVault.hasStoredPassword() else {
            statusMessage = "Face unlock is on, but no password is stored yet."
            return
        }

        // Match Glance: a deselected trigger skips auto-scan while still arming hover-to-start,
        // and any selected trigger (.onWake, .onLock) auto-scans immediately.
        let shouldAutoScan = NotchPulseFaceIDSettings.shared.unlockTriggers.contains(signal)

        // Headless has nothing to arm/hover, so if this signal isn't selected there's nothing to do — and hasArmedForCurrentLock
        // must stay false, or a later selected signal could never fire (nothing else calls arm() to reset it).
        guard showsUI || shouldAutoScan else { return }

        hasArmedForCurrentLock = true
        if shouldAutoScan {
            lastWakeArmedAt = .now
            lastWakeTimestamp = nil
        }
        ArcFaceEmbedder.warmUp()
        NotchPulseVault.preflightKeychainAuthorization()
        if NotchPulseFaceEnrollmentStore.shared.activeIdentities.isEmpty {
            NotchPulseFaceEnrollmentStore.shared.reloadIfUnlocked()
        }
        Task { [weak self] in
            await self?.arm(autoScan: shouldAutoScan)
        }
    }

    /// Whether the last wake arm was recent enough to be part of the same wake burst rather than a new one.
    private var isWithinRecentWakeBurst: Bool {
        guard let lastWakeArmedAt else { return false }
        return ContinuousClock.now - lastWakeArmedAt < rearmDebounce
    }

    /// nil for signals that shouldn't arm anything — including a nil `lastEvent`, or the first observation would fire regardless of user selection.
    private func requiredTrigger(for event: LockEventKind?) -> UnlockTrigger? {
        switch event {
        case .wake: return .onWake
        case .screenLocked: return .onLock
        case .screenUnlocked, .willSleep, nil: return nil
        }
    }

    private func disarmOverlay() {
        evaluateTask?.cancel()
        evaluateTask = nil
        scanTask?.cancel()
        scanTask = nil
        // Bumping makes any cycle still suspended at `await camera.start()` inert, rather than resuming and re-showing the overlay.
        scanGeneration &+= 1
        autoRetryTask?.cancel()
        autoRetryTask = nil
        camera.stop()
        FaceIDOverlayController.shared.disarm()
        // Covers isEnabled being switched off directly, keeping "disarmed" and "not listening for space" in lockstep.
        spaceKeyMonitor.stop()
    }

    /// Idempotent and safe to call on every lock/wake event. Deliberately does not prompt for Input Monitoring — a missing grant just means "don't listen."
    private func updateSpaceMonitor() {
        let shouldListen = isEnabled
            && NotchPulseFaceIDSettings.shared.unlockTriggers.contains(.onSpace)
            && NotchPulseLockMonitor.isScreenActuallyLocked()
            && NotchPulseSpaceKeyMonitor.hasInputMonitoringAccess()
        if shouldListen {
            spaceKeyMonitor.start()
        } else {
            spaceKeyMonitor.stop()
        }
    }

    /// Runs the same gate chain as `evaluateTrigger`, then starts a scan. Independent of `NotchPulseLockMonitor` events, so doesn't touch `hasArmedForCurrentLock`.
    private func handleSpaceKeyPress() {
        guard isEnabled,
              NotchPulseFaceIDSettings.shared.unlockTriggers.contains(.onSpace),
              NotchPulseLockMonitor.isScreenActuallyLocked(),
              NotchGeometry.preferredScreen() != nil,
              NotchPulseVault.isSessionUnlocked,
              NotchPulseVault.hasStoredPassword()
        else { return }

        // Already looking — swallows auto-repeat/double-presses and lets "On wake"/"On lock" override "On space" with no special-casing.
        guard FaceIDOverlayController.shared.phase != .scanning else { return }

        guard showsUI else {
            // Headless: no overlay, just scan.
            startScanCycle()
            return
        }
        if FaceIDOverlayController.shared.isArmed {
            // Closed pill/notch already up — expand and scan, like a hover retry.
            startScanCycle()
        } else {
            Task { [weak self] in await self?.arm(autoScan: true) }
        }
    }

    /// Either way the overlay still arms — a deselected trigger only skips the automatic scan, leaving hover-to-start available.
    private func arm(autoScan: Bool) async {
        guard NotchPulseLockMonitor.isScreenActuallyLocked() else { return }
        guard showsUI else {
            // Headless: evaluateTrigger() already guaranteed autoScan is true here, so this is just "start scanning."
            startScanCycle()
            return
        }

        // Camera stays completely OFF while idle in closed mode on lock screen (0% CPU, no green dot).
        // If autoScan is true, do NOT stop-then-start immediately as rapid sensor cycling wedges hardware drivers.
        if !autoScan {
            camera.stop()
        }
        guard NotchPulseLockMonitor.isScreenActuallyLocked() else { return }

        FaceIDOverlayController.shared.arm { [weak self] in
            self?.startScanCycle()
        }
        if autoScan {
            startScanCycle()
        }
    }

    /// Called on arm, and again whenever the overlay hover-activates.
    func startScanManually() {
        startScanCycle()
    }

    private func startScanCycle() {
        scanTask?.cancel()
        autoRetryTask?.cancel()
        autoRetryTask = nil
        scanGeneration &+= 1
        let generation = scanGeneration
        scanTask = Task { [weak self] in
            await self?.runScanCycle(generation: generation)
        }
    }

    private func runScanCycle(generation: Int) async {
        defer {
            if generation == scanGeneration {
                scanTask = nil
            }
        }
        guard NotchPulseLockMonitor.isScreenActuallyLocked() else { return }

        let showsUI = self.showsUI
        if showsUI {
            // Expand into Face ID scanning UI immediately on frame 0 instead of sitting as a
            // black closed block for 1-2.5s while AVCaptureSession hardware cold-starts.
            // observeScanWindow() resets the timeout once the first real camera frame arrives.
            FaceIDOverlayController.shared.beginScanning()
        }
        statusMessage = "Looking for your face…"

        await camera.start(processingFrames: true, allowAccessPrompt: false)
        guard generation == scanGeneration else {
            camera.stop()
            return
        }
        camera.resumeProcessing()

        if let error = camera.errorMessage {
            statusMessage = error
            camera.stop()
            if showsUI {
                FaceIDOverlayController.shared.finish(success: false)
                let retryDelay = FaceIDOverlayController.shared.failureHoldDuration
                    + FaceIDOverlayController.shared.collapseAnimationDuration
                    + .milliseconds(80)
                scheduleAutoRetryIfEnabled(after: retryDelay)
            } else {
                scheduleAutoRetryIfEnabled(after: headlessRetryDelay)
            }
            return
        }

        let outcome = await observeScanWindow(
            scanWindowSeconds: scanWindowDuration,
            requireOverlayScanning: showsUI
        )

        // A newer cycle now owns the camera and overlay — leave both alone, and leave the auto-retry one-shot unspent.
        guard generation == scanGeneration else { return }

        // Stop camera immediately after scan window resolves (preserves privacy, hardware, and battery)
        camera.stop()

        switch outcome {
        case .matched:
            // The unlock already happened inside observeScanWindow — this only decides whether anything is shown about it.
            if showsUI {
                FaceIDOverlayController.shared.finish(success: true)
            }
        case .consistentlyWrongFace:
            statusMessage = "Face not recognized."
            if showsUI {
                FaceIDOverlayController.shared.finish(success: false)
                statusMessage = "Face not recognized — hover the notch to try again."
                let retryDelay = FaceIDOverlayController.shared.failureHoldDuration
                    + FaceIDOverlayController.shared.collapseAnimationDuration
                    + .milliseconds(80)
                scheduleAutoRetryIfEnabled(after: retryDelay)
            } else {
                scheduleAutoRetryIfEnabled(after: headlessRetryDelay)
            }
        case .spoofSuspected:
            statusMessage = "Couldn't confirm a live face."
            if showsUI {
                FaceIDOverlayController.shared.finish(success: false)
                statusMessage = "Couldn't confirm a live face — hover the notch to try again."
                let retryDelay = FaceIDOverlayController.shared.failureHoldDuration
                    + FaceIDOverlayController.shared.collapseAnimationDuration
                    + .milliseconds(80)
                scheduleAutoRetryIfEnabled(after: retryDelay)
            } else {
                scheduleAutoRetryIfEnabled(after: headlessRetryDelay)
            }
        case .noResolution:
            statusMessage = "No face detected."
            if showsUI {
                // No explicit collapse call: FaceIDOverlayController's own scanning timeout fires on the same mark and collapses itself.
                statusMessage = "No face detected — hover the notch to try again."
                scheduleAutoRetryIfEnabled(after: FaceIDOverlayController.shared.collapseAnimationDuration)
            } else {
                scheduleAutoRetryIfEnabled(after: headlessRetryDelay)
            }
        }
    }

    /// `delay` waits out whatever the overlay is still showing so the retry doesn't start underneath the previous outcome.
    private func scheduleAutoRetryIfEnabled(after delay: Duration) {
        guard NotchPulseFaceIDSettings.shared.autoRetryOnce, !hasAutoRetriedForCurrentLock else { return }
        hasAutoRetriedForCurrentLock = true
        autoRetryTask?.cancel()
        autoRetryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            // Re-check rather than trust the delay: the user may have unlocked by password or retried manually while this waited.
            guard NotchPulseLockMonitor.isScreenActuallyLocked(), self.isEnabled else { return }
            if self.showsUI {
                guard FaceIDOverlayController.shared.phase == .closed else { return }
            }
            self.startScanCycle()
        }
    }

    private enum ScanOutcome {
        case matched
        case consistentlyWrongFace
        /// A deny cue (glare, device rectangle) fired — actively rejected as a spoof regardless of match. Same failure path as `.consistentlyWrongFace`.
        case spoofSuspected
        case noResolution
    }

    /// Recognition and liveness run concurrently and each latches when it succeeds, so unlock fires the moment the second lands;
    /// liveness never fails the scan by staying undecided, it just keeps scanning until `scanDeadline`.
    /// `requireOverlayScanning` bails early once the overlay's own timeout collapses the UI — only applied when there is an
    /// overlay, since headlessly `phase` never becomes `.scanning` at all.
    private func observeScanWindow(scanWindowSeconds: TimeInterval, requireOverlayScanning: Bool) async -> ScanOutcome {
        let livenessEnabled = NotchPulseFaceIDSettings.shared.livenessChecksEnabled
        let liveness = NotchPulseLivenessAnalyzer()
        liveness.modeProvider = { NotchPulseFaceIDSettings.shared.livenessMode }
        var consecutiveWrongFaceFrames = 0

        /// Cleared the moment a detected face fails to match, so a latched match can't be handed to whoever steps in next.
        var readyMatch: ScoredIdentity?
        /// Turning liveness off in Settings makes this half permanently ready.
        var livenessConfirmed = !livenessEnabled
        /// Last frame's selected face, passed back so `selectDominantFace` stays on the same person instead of flip-flopping.
        var lastFaceBoundingBox: CGRect?
        /// Cheap way to detect "no new camera frame yet" vs. "fresh frame" — without it a repeat frame would corrupt the liveness motion signal.
        var lastProcessedFrameID: UInt64?
        var hasAttemptedStallRecovery = false
        
        let loopStartedAt = ContinuousClock.now
        let maxSensorWaitDeadline = loopStartedAt + .seconds(4.0)
        
        var firstValidFrameAt: ContinuousClock.Instant?
        var scanDeadline: ContinuousClock.Instant = loopStartedAt + .seconds(scanWindowSeconds + 2.0)
        let lidGracePeriod: Duration = .milliseconds(500)

        while ContinuousClock.now < scanDeadline, !Task.isCancelled,
              !requireOverlayScanning || FaceIDOverlayController.shared.phase == .scanning {
            guard NotchPulseLockMonitor.isScreenActuallyLocked() else { return .noResolution }

            guard let frame = camera.currentFrame, frame.id != lastProcessedFrameID else {
                let elapsed = ContinuousClock.now - loopStartedAt
                if firstValidFrameAt == nil && ContinuousClock.now > maxSensorWaitDeadline {
                    return .noResolution
                }
                if !hasAttemptedStallRecovery && elapsed > .milliseconds(1200) && lastProcessedFrameID == nil {
                    hasAttemptedStallRecovery = true
                    await camera.recoverStalledSession()
                }
                // 20ms keeps the liveness window's sample count high while staying close to the camera's native ~33ms cadence.
                try? await Task.sleep(nanoseconds: 20_000_000)
                continue
            }
            lastProcessedFrameID = frame.id

            // Once the first real camera frame arrives, anchor the recognition deadline and sync overlay timeout
            if firstValidFrameAt == nil {
                firstValidFrameAt = ContinuousClock.now
                scanDeadline = ContinuousClock.now + .seconds(scanWindowSeconds)
                if showsUI {
                    FaceIDOverlayController.shared.resetScanningTimeout(duration: .seconds(scanWindowSeconds))
                }
            }

            let firstFrameInstant = firstValidFrameAt ?? loopStartedAt
            let timeSinceFirstFrame = ContinuousClock.now - firstFrameInstant
            let isLidWarmingUp = timeSinceFirstFrame < lidGracePeriod

            // Dropped entirely (not fed to liveness or the streak) — a half-exposed frame is noise for both gates.
            if timeSinceFirstFrame < cameraWarmUpCeiling,
               timeSinceFirstFrame < cameraWarmUpFloor || camera.isAdjustingExposure {
                try? await Task.sleep(nanoseconds: 20_000_000)
                continue
            }

            let pipeline = self.pipeline
            let previousBoundingBox = lastFaceBoundingBox
            let outcome = await Task.detached(priority: .userInitiated) { () -> (FaceRecognitionResult, LivenessFrame)? in
                guard let result = try? pipeline.recognize(in: frame, preferNear: previousBoundingBox) else { return nil }
                let faceCrop = NotchPulseCamera.renderCrop(from: frame, imageRect: result.face.boundingBox)
                return (result, NotchPulseLivenessFeatures.extract(from: result, frame: frame.image, faceCrop: faceCrop))
            }.value

            guard let (result, livenessFrame) = outcome else {
                consecutiveWrongFaceFrames = 0
                lastFaceBoundingBox = nil
                try? await Task.sleep(nanoseconds: 20_000_000)
                continue
            }
            lastFaceBoundingBox = result.face.normalizedBoundingBox

            // Fed regardless of match, so liveness stays a genuinely independent gate rather than one starved by recognition confidence.
            // Skip feeding frames during `isLidWarmingUp` because LivenessEvaluator permanently latches deny cues —
            // feeding overexposed cold-start frames would poison the latch and immediately deny once warm-up ends.
            var confirmingCue: LivenessCue?
            if livenessEnabled && !isLidWarmingUp {
                let snapshot = liveness.observe(livenessFrame)
                switch snapshot.decision {
                case .denied(let cue):
                    lastOutcome = snapshot.decision.denialReason
                    NSLog("[FaceID-Coordinator] Liveness denied by %@ (level=%.3f, conf=%.2f): %@",
                          cue.rawValue,
                          snapshot.state(for: cue).reading.level,
                          snapshot.state(for: cue).reading.confidence,
                          snapshot.decision.denialReason ?? "unknown")
                    return .spoofSuspected
                case .confirmed(let cue):
                    livenessConfirmed = true
                    confirmingCue = cue
                case .pending:
                    break
                }
            }

            // `activeIdentities`, not `identities`: someone switched off on the Your Face page stays enrolled but must not unlock.
            let scored = pipeline.score(result.embedding, against: NotchPulseFaceEnrollmentStore.shared.activeIdentities)
            let matched = pipeline.bestMatch(in: scored, threshold: matchThreshold)

            if let matched {
                consecutiveWrongFaceFrames = 0
                readyMatch = matched
            } else {
                readyMatch = nil
                let isQualityAcceptable = (result.quality ?? result.face.quality ?? 0) >= 0.25
                if !isLidWarmingUp && isQualityAcceptable {
                    consecutiveWrongFaceFrames += 1
                    if consecutiveWrongFaceFrames >= wrongFaceStreakThreshold {
                        if let best = scored.first {
                            NSLog("[FaceID-Coordinator] Face rejected (threshold=%.2f): centroid=%.3f frontal=%.3f maxSample=%.3f",
                                  matchThreshold, best.centroidSimilarity, best.frontalSimilarity ?? -1, best.maxSampleSimilarity)
                        }
                        return .consistentlyWrongFace
                    }
                } else {
                    consecutiveWrongFaceFrames = 0
                }
            }

            if let readyMatch, livenessConfirmed {
                statusMessage = "Recognized — unlocking…"
                let livenessNote = livenessEnabled
                    ? (confirmingCue.map { "live via \($0.title)" } ?? "liveness clear")
                    : "liveness off"
                lastOutcome = "Matched \(readyMatch.identity.name) at \(String(format: "%.3f", readyMatch.bestTemplateSimilarity)), \(livenessNote)."
                NSLog("[FaceID-Coordinator] Face matched! \(lastOutcome ?? ""). Injecting stored password...")
                await pocController.injectStoredPassword(requireAuthoritativeLock: true)
                await MainActor.run {
                    LockScreenWakeObserver.shared.handleUnlockTransition(animated: true)
                }
                return .matched
            }

            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return .noResolution
    }
}
