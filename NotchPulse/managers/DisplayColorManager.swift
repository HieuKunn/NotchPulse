//
//  DisplayColorManager.swift
//  NotchPulse
//
//  Native macOS display color calibration, ColorSync ICC profile switching,
//  gentle anti-haze LUT engine, user-calibrated Reference Standard, and hardware DDC contrast.
//

import AppKit
import ApplicationServices
import ColorSync
import CoreGraphics
import Defaults
import Foundation

// MARK: - Models

enum DisplayColorPreset: String, Codable, CaseIterable, Identifiable {
    case systemDefault
    case macMatch
    case antiHaze
    case cinemaWarm
    case crispCool
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .systemDefault: return loc("System Default")
        case .macMatch: return loc("Match Mac (Clean & Balanced)")
        case .antiHaze: return loc("Anti-Haze (Subtle Deep Black)")
        case .cinemaWarm: return loc("Cinema Warm")
        case .crispCool: return loc("Crisp Cool")
        case .custom: return loc("Custom")
        }
    }

    var subtitle: String {
        switch self {
        case .systemDefault:
            return loc("No software color adjustment; uses macOS default output.")
        case .macMatch:
            return loc("Clean sRGB profile with light contrast and balanced tone without crushing shadows.")
        case .antiHaze:
            return loc("Gently clears milky HDMI gray haze while preserving full shadow detail.")
        case .cinemaWarm:
            return loc("Slightly warmer white point with smooth contrast for comfortable viewing.")
        case .crispCool:
            return loc("Clean, slightly cooler white point with crisp midtone clarity.")
        case .custom:
            return loc("Your custom fine-tuned calibration for this display.")
        }
    }
}

enum DisplayICCMode: String, Codable, CaseIterable, Identifiable {
    case systemDefault
    case sRGB
    case displayP3
    case matchBuiltinMac
    case rec709

    var id: String { rawValue }

    var title: String {
        switch self {
        case .systemDefault: return loc("System Default (EDID)")
        case .sRGB: return loc("sRGB IEC61966-2.1 (Recommended for External)")
        case .displayP3: return loc("Display P3")
        case .matchBuiltinMac: return loc("Match Built-in Mac Profile")
        case .rec709: return loc("Rec. 709 (ITU-709)")
        }
    }
}

struct DisplayColorProfile: Codable, Equatable {
    var isEnabled: Bool = false
    var preset: DisplayColorPreset = .systemDefault
    var iccMode: DisplayICCMode = .systemDefault

    /// Gentle compensation for Limited Range RGB / YPbPr haze without crushing dark grays
    var antiHazeFullRange: Bool = false
    /// Subtle black floor tightening (0.0 ... 0.10)
    var blackLevel: Double = 0.0
    /// Gamma exponent multiplier (0.70 ... 1.40; 1.0 = neutral)
    var gamma: Double = 1.0
    /// Midtone contrast multiplier (0.70 ... 1.35; 1.0 = neutral)
    var contrast: Double = 1.0
    /// White point warmth (-1.0 Cool ... +1.0 Warm)
    var warmth: Double = 0.0
    /// Green-Magenta tint (-1.0 Green ... +1.0 Magenta)
    var tint: Double = 0.0
    /// Individual RGB channel gains (0.50 ... 1.00)
    var redGain: Double = 1.0
    var greenGain: Double = 1.0
    var blueGain: Double = 1.0
    /// Use Gamma LUT software brightness (auto-enabled when external monitor ignores hardware DDC writes)
    var useSoftwareBrightness: Bool = false

    var isLUTNeutral: Bool {
        !antiHazeFullRange &&
        abs(blackLevel) < 0.001 &&
        abs(gamma - 1.0) < 0.001 &&
        abs(contrast - 1.0) < 0.001 &&
        abs(warmth) < 0.001 &&
        abs(tint) < 0.001 &&
        abs(redGain - 1.0) < 0.001 &&
        abs(greenGain - 1.0) < 0.001 &&
        abs(blueGain - 1.0) < 0.001
    }

    static let neutral = DisplayColorProfile()

    static func forPreset(_ preset: DisplayColorPreset) -> DisplayColorProfile {
        switch preset {
        case .systemDefault:
            return .neutral
        case .macMatch:
            return DisplayColorProfile(
                isEnabled: true,
                preset: .macMatch,
                iccMode: .sRGB,
                antiHazeFullRange: false,
                blackLevel: 0.0,
                gamma: 1.02,
                contrast: 1.03,
                warmth: 0.03,
                tint: 0.0,
                redGain: 1.0,
                greenGain: 1.0,
                blueGain: 1.0
            )
        case .antiHaze:
            return DisplayColorProfile(
                isEnabled: true,
                preset: .antiHaze,
                iccMode: .sRGB,
                antiHazeFullRange: true,
                blackLevel: 0.015,
                gamma: 1.04,
                contrast: 1.04,
                warmth: 0.0,
                tint: 0.0,
                redGain: 1.0,
                greenGain: 1.0,
                blueGain: 1.0
            )
        case .cinemaWarm:
            return DisplayColorProfile(
                isEnabled: true,
                preset: .cinemaWarm,
                iccMode: .displayP3,
                antiHazeFullRange: false,
                blackLevel: 0.01,
                gamma: 1.04,
                contrast: 1.03,
                warmth: 0.16,
                tint: 0.0,
                redGain: 1.0,
                greenGain: 0.99,
                blueGain: 0.97
            )
        case .crispCool:
            return DisplayColorProfile(
                isEnabled: true,
                preset: .crispCool,
                iccMode: .sRGB,
                antiHazeFullRange: false,
                blackLevel: 0.0,
                gamma: 1.02,
                contrast: 1.04,
                warmth: -0.10,
                tint: 0.0,
                redGain: 0.99,
                greenGain: 1.0,
                blueGain: 1.0
            )
        case .custom:
            var p = DisplayColorProfile.forPreset(.macMatch)
            p.preset = .custom
            return p
        }
    }
}

// MARK: - DisplayColorManager

@MainActor
final class DisplayColorManager: ObservableObject {
    static let shared = DisplayColorManager()

    @Published private(set) var profilesByKey: [String: DisplayColorProfile] = [:]
    @Published private(set) var referenceProfile: DisplayColorProfile?
    @Published private(set) var hardwareContrastCache: [CGDirectDisplayID: Float] = [:]
    @Published private(set) var currentICCNameByDisplay: [CGDirectDisplayID: String] = [:]
    @Published private(set) var softwareBrightnessByDisplay: [CGDirectDisplayID: Float] = [:]

    private let client = XPCHelperClient.shared
    private var pendingContrastWrites: [CGDirectDisplayID: Float] = [:]
    private var activeContrastTasks: [CGDirectDisplayID: Task<Void, Never>] = [:]
    private var reapplyTask: Task<Void, Never>?

    /// Prevents ColorSyncDeviceSetCustomProfiles -> didChangeScreenParametersNotification infinite flicker loops
    private var lastKnownDisplayIDs: Set<CGDirectDisplayID> = []
    private var lastColorSyncWriteAt: Date = .distantPast

    private init() {
        loadSavedProfiles()
        loadReferenceProfile()
        lastKnownDisplayIDs = currentConnectedDisplayIDs()
        setupObservers()
        // Only apply profiles the user explicitly saved; never force-override displays unprompted
        scheduleReapplyAll(delay: 0.5, updateICC: true)
    }

    // MARK: - Persistence

    private func loadSavedProfiles() {
        let data = Defaults[.savedDisplayColorProfilesData]
        guard !data.isEmpty,
              var decoded = try? JSONDecoder().decode([String: DisplayColorProfile].self, from: data) else {
            return
        }
        // Sanitize any legacy over-dark auto-generated Build 520 profiles
        var migrated = false
        for (key, prof) in decoded {
            if prof.preset == .macMatch && prof.iccMode == .matchBuiltinMac && prof.antiHazeFullRange && prof.blackLevel >= 0.029 {
                decoded.removeValue(forKey: key)
                migrated = true
            }
        }
        profilesByKey = decoded
        if migrated {
            persistProfiles()
        }
    }

    private func persistProfiles() {
        if let encoded = try? JSONEncoder().encode(profilesByKey) {
            Defaults[.savedDisplayColorProfilesData] = encoded
        }
    }

    private func loadReferenceProfile() {
        let data = Defaults[.referenceDisplayColorProfileData]
        guard !data.isEmpty,
              let decoded = try? JSONDecoder().decode(DisplayColorProfile.self, from: data) else {
            referenceProfile = nil
            return
        }
        referenceProfile = decoded
    }

    private func persistReferenceProfile() {
        if let ref = referenceProfile,
           let encoded = try? JSONEncoder().encode(ref) {
            Defaults[.referenceDisplayColorProfileData] = encoded
        } else {
            Defaults[.referenceDisplayColorProfileData] = Data()
        }
    }

    // MARK: - User-Calibrated Reference Standard

    /// Saves the selected display's current manual calibration as the user's personal Reference Standard
    /// so it can be applied to other external displays on demand or automatically on connect.
    func saveAsReferenceStandard(from displayID: CGDirectDisplayID) {
        var snapshot = profile(for: displayID)
        snapshot.isEnabled = true
        // Never copy software-brightness fallback flag across different monitors
        snapshot.useSoftwareBrightness = false
        // If user calibrated on Built-in Mac with System Default ICC, use sRGB/Display P3 when applying to externals
        if CGDisplayIsBuiltin(displayID) != 0 && snapshot.iccMode == .systemDefault {
            snapshot.iccMode = .sRGB
        }
        referenceProfile = snapshot
        persistReferenceProfile()
    }

    func applyReferenceStandard(to displayID: CGDirectDisplayID) {
        guard var ref = referenceProfile else {
            applyPreset(.macMatch, for: displayID)
            return
        }
        ref.isEnabled = true
        ref.useSoftwareBrightness = profile(for: displayID).useSoftwareBrightness
        updateProfile(ref, for: displayID, applyICC: true)
    }

    func clearReferenceStandard() {
        referenceProfile = nil
        persistReferenceProfile()
    }

    func storageKey(for displayID: CGDirectDisplayID) -> String {
        BrightnessManager.persistentKeys(for: displayID).first ?? "id_\(displayID)"
    }

    func profile(for displayID: CGDirectDisplayID) -> DisplayColorProfile {
        for key in BrightnessManager.persistentKeys(for: displayID) {
            if let existing = profilesByKey[key] {
                return existing
            }
        }
        return .neutral
    }

    func hasSavedProfile(for displayID: CGDirectDisplayID) -> Bool {
        for key in BrightnessManager.persistentKeys(for: displayID) {
            if profilesByKey[key] != nil {
                return true
            }
        }
        return false
    }

    // MARK: - Public Mutation API

    func updateProfile(_ profile: DisplayColorProfile, for displayID: CGDirectDisplayID, applyICC: Bool = true) {
        let keys = BrightnessManager.persistentKeys(for: displayID)
        guard let primaryKey = keys.first else { return }

        let previousICC = self.profile(for: displayID).iccMode
        let previousEnabled = self.profile(for: displayID).isEnabled

        profilesByKey[primaryKey] = profile
        for secondaryKey in keys.dropFirst() {
            profilesByKey.removeValue(forKey: secondaryKey)
        }
        persistProfiles()

        let shouldUpdateICC = applyICC && (previousICC != profile.iccMode || previousEnabled != profile.isEnabled)
        apply(profile: profile, to: displayID, updateICC: shouldUpdateICC)
    }

    func applyPreset(_ preset: DisplayColorPreset, for displayID: CGDirectDisplayID) {
        var newProfile = DisplayColorProfile.forPreset(preset)
        newProfile.useSoftwareBrightness = profile(for: displayID).useSoftwareBrightness
        updateProfile(newProfile, for: displayID, applyICC: true)
    }

    func setSoftwareBrightness(_ value: Float, for displayID: CGDirectDisplayID) {
        let clamped = max(0.0, min(1.0, value))
        // Keep a safe 15% minimum luminance floor so software dimming can never black out a screen
        let effectiveGain: Float = 0.15 + clamped * 0.85
        softwareBrightnessByDisplay[displayID] = effectiveGain
        let prof = profile(for: displayID)
        apply(profile: prof, to: displayID, updateICC: false)
    }

    func clearSoftwareBrightness(for displayID: CGDirectDisplayID) {
        softwareBrightnessByDisplay.removeValue(forKey: displayID)
        let prof = profile(for: displayID)
        apply(profile: prof, to: displayID, updateICC: false)
    }

    func enableSoftwareBrightnessFallback(for displayID: CGDirectDisplayID, initialBrightness: Float) {
        var updated = profile(for: displayID)
        if !updated.useSoftwareBrightness {
            updated.useSoftwareBrightness = true
            updateProfile(updated, for: displayID, applyICC: false)
        }
        setSoftwareBrightness(initialBrightness, for: displayID)
    }

    func resetDisplay(_ displayID: CGDirectDisplayID) {
        let keys = BrightnessManager.persistentKeys(for: displayID)
        for key in keys {
            profilesByKey.removeValue(forKey: key)
        }
        persistProfiles()
        softwareBrightnessByDisplay.removeValue(forKey: displayID)

        setCustomICCProfile(mode: .systemDefault, for: displayID)
        applyIdentityLUT(for: displayID)
        refreshICCName(for: displayID)
    }

    func reapplyAllConnectedDisplays(
        autoMatchNewExternal: Bool = Defaults[.autoMatchExternalDisplayColor],
        updateICC: Bool = true
    ) {
        let displays = BrightnessManager.shared.availableDisplays()
        for target in displays {
            if hasSavedProfile(for: target.id) {
                let p = profile(for: target.id)
                if p.useSoftwareBrightness, let savedB = BrightnessManager.savedBrightness(for: target.id) {
                    softwareBrightnessByDisplay[target.id] = 0.15 + max(0.0, min(1.0, savedB)) * 0.85
                }
                apply(profile: p, to: target.id, updateICC: updateICC)
            } else if autoMatchNewExternal && !target.isBuiltin && !target.isSidecarOrVirtual {
                if let ref = referenceProfile {
                    applyReferenceStandard(to: target.id)
                } else {
                    let gentleMatch = DisplayColorProfile.forPreset(.macMatch)
                    updateProfile(gentleMatch, for: target.id, applyICC: true)
                }
            } else {
                refreshICCName(for: target.id)
            }
        }
    }

    // MARK: - Hardware DDC Contrast

    func loadHardwareContrast(for displayID: CGDirectDisplayID) {
        guard CGDisplayIsBuiltin(displayID) == 0 else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let val = await self.client.currentDisplayContrast(for: displayID) {
                self.hardwareContrastCache[displayID] = val
            }
        }
    }

    func setHardwareContrast(_ value: Float, for displayID: CGDirectDisplayID) {
        guard CGDisplayIsBuiltin(displayID) == 0 else { return }
        let clamped = max(0, min(1, value))
        hardwareContrastCache[displayID] = clamped
        pendingContrastWrites[displayID] = clamped

        if activeContrastTasks[displayID] == nil {
            activeContrastTasks[displayID] = Task { [weak self] in
                while let nextValue = self?.pendingContrastWrites.removeValue(forKey: displayID) {
                    _ = await self?.client.setDisplayContrast(nextValue, for: displayID)
                    try? await Task.sleep(nanoseconds: 35_000_000)
                }
                self?.activeContrastTasks[displayID] = nil
            }
        }
    }

    // MARK: - Core Apply Pipeline

    private func apply(profile: DisplayColorProfile, to displayID: CGDirectDisplayID, updateICC: Bool) {
        if updateICC {
            let effectiveICC: DisplayICCMode = profile.isEnabled ? profile.iccMode : .systemDefault
            setCustomICCProfile(mode: effectiveICC, for: displayID)
        }

        let brightnessGain = Double(softwareBrightnessByDisplay[displayID] ?? 1.0)
        let needsColorLUT = profile.isEnabled && !profile.isLUTNeutral
        let needsBrightnessLUT = brightnessGain < 0.999

        if !needsColorLUT && !needsBrightnessLUT {
            applyIdentityLUT(for: displayID)
        } else {
            applyColorLUT(
                profile: needsColorLUT ? profile : .neutral,
                brightnessGain: brightnessGain,
                to: displayID
            )
        }

        refreshICCName(for: displayID)
    }

    // MARK: - 256-Entry RGB Transfer Table (Gentle Anti-Haze / Gamma / Contrast / White Point)

    private func applyIdentityLUT(for displayID: CGDirectDisplayID) {
        let count = 256
        var table = [CGGammaValue](repeating: 0, count: count)
        for i in 0..<count {
            table[i] = CGGammaValue(i) / CGGammaValue(count - 1)
        }
        CGSetDisplayTransferByTable(displayID, UInt32(count), table, table, table)
    }

    private func applyColorLUT(profile: DisplayColorProfile, brightnessGain: Double = 1.0, to displayID: CGDirectDisplayID) {
        let count = 256
        var redTable = [CGGammaValue](repeating: 0, count: count)
        var greenTable = [CGGammaValue](repeating: 0, count: count)
        var blueTable = [CGGammaValue](repeating: 0, count: count)

        let warmth = max(-1.0, min(1.0, profile.warmth))
        let tint = max(-1.0, min(1.0, profile.tint))

        let warmR = warmth < 0 ? (1.0 + warmth * 0.14) : 1.0
        let warmG = warmth > 0 ? (1.0 - warmth * 0.04) : (1.0 + warmth * 0.03)
        let warmB = warmth > 0 ? (1.0 - warmth * 0.18) : 1.0

        let tintR = tint < 0 ? (1.0 + tint * 0.08) : 1.0
        let tintG = tint > 0 ? (1.0 - tint * 0.12) : 1.0
        let tintB = tint < 0 ? (1.0 + tint * 0.08) : 1.0

        let rGain = max(0.08, min(1.0, profile.redGain * warmR * tintR * brightnessGain))
        let gGain = max(0.08, min(1.0, profile.greenGain * warmG * tintG * brightnessGain))
        let bGain = max(0.08, min(1.0, profile.blueGain * warmB * tintB * brightnessGain))

        // Gentle Anti-Haze: smooth shadow tightening without hard-crushing dark grays to pure black
        let baseBlackFloor = profile.antiHazeFullRange ? 0.015 : 0.0
        let userBlackFloor = max(0.0, min(0.10, profile.blackLevel))
        let totalBlackFloor = min(0.11, baseBlackFloor + userBlackFloor)
        let whiteCeiling = profile.antiHazeFullRange ? 0.99 : 1.0
        let span = max(0.5, whiteCeiling - totalBlackFloor)

        let gammaExp = max(0.65, min(1.5, profile.gamma))
        let contrast = max(0.65, min(1.4, profile.contrast))

        for i in 0..<count {
            let x = Double(i) / Double(count - 1)

            // 1. Subtle black-point lift removal
            var v: Double
            if totalBlackFloor > 0.0001 {
                v = (x - totalBlackFloor) / span
                v = max(0.0, min(1.0, v))
            } else {
                v = x
            }

            // 2. Gamma curve
            if v > 0.0 && abs(gammaExp - 1.0) > 0.001 {
                v = pow(v, gammaExp)
            }

            // 3. Contrast around 0.5 midpoint
            if abs(contrast - 1.0) > 0.001 {
                v = (v - 0.5) * contrast + 0.5
                v = max(0.0, min(1.0, v))
            }

            redTable[i] = CGGammaValue(max(0.0, min(1.0, v * rGain)))
            greenTable[i] = CGGammaValue(max(0.0, min(1.0, v * gGain)))
            blueTable[i] = CGGammaValue(max(0.0, min(1.0, v * bGain)))
        }

        CGSetDisplayTransferByTable(displayID, UInt32(count), redTable, greenTable, blueTable)
    }

    // MARK: - ColorSync ICC Profile Engine (Flicker-Free Diff Check)

    private func setCustomICCProfile(mode: DisplayICCMode, for displayID: CGDirectDisplayID) {
        guard let uuidUnmanaged = CGDisplayCreateUUIDFromDisplayID(displayID) else { return }
        let uuid = uuidUnmanaged.takeRetainedValue()
        let deviceClass = kColorSyncDisplayDeviceClass.takeUnretainedValue()
        let defaultScope = kColorSyncDeviceDefaultProfileID.takeUnretainedValue()

        if mode == .systemDefault {
            // Skip writing if no custom profile is currently set (prevents unnecessary WindowServer redraw/flicker)
            guard hasCustomICCProfile(for: uuid) else { return }
            lastColorSyncWriteAt = Date()
            var dict: [CFString: Any] = [
                defaultScope: kCFNull as Any,
                "HDMI HD" as CFString: kCFNull as Any
            ]
            for factoryKey in factoryProfileKeys(for: uuid) {
                dict[factoryKey as CFString] = kCFNull as Any
            }
            ColorSyncDeviceSetCustomProfiles(deviceClass, uuid, dict as CFDictionary)
            return
        }

        guard let targetURL = iccProfileURL(for: mode) else { return }
        // Skip writing if this exact ICC profile is ALREADY active on the display (prevents infinite flicker loop!)
        if let currentURL = activeICCProfileURL(for: displayID),
           currentURL.standardizedFileURL == targetURL.standardizedFileURL {
            return
        }

        lastColorSyncWriteAt = Date()
        var dict: [CFString: Any] = [
            defaultScope: targetURL as CFURL,
            "HDMI HD" as CFString: targetURL as CFURL
        ]
        for factoryKey in factoryProfileKeys(for: uuid) {
            dict[factoryKey as CFString] = targetURL as CFURL
        }
        ColorSyncDeviceSetCustomProfiles(deviceClass, uuid, dict as CFDictionary)
    }

    private func hasCustomICCProfile(for uuid: CFUUID) -> Bool {
        let deviceClass = kColorSyncDisplayDeviceClass.takeUnretainedValue()
        guard let infoUnmanaged = ColorSyncDeviceCopyDeviceInfo(deviceClass, uuid) else { return false }
        let info = infoUnmanaged.takeRetainedValue() as NSDictionary
        if let customProfiles = info[kColorSyncCustomProfiles.takeUnretainedValue() as String] as? NSDictionary,
           customProfiles.count > 0 {
            return true
        }
        return false
    }

    private func factoryProfileKeys(for uuid: CFUUID) -> [String] {
        let deviceClass = kColorSyncDisplayDeviceClass.takeUnretainedValue()
        guard let infoUnmanaged = ColorSyncDeviceCopyDeviceInfo(deviceClass, uuid) else { return [] }
        let info = infoUnmanaged.takeRetainedValue() as NSDictionary
        guard let factoryProfiles = info[kColorSyncFactoryProfiles.takeUnretainedValue() as String] as? NSDictionary else {
            return []
        }
        return factoryProfiles.allKeys.compactMap { $0 as? String }
    }

    private func iccProfileURL(for mode: DisplayICCMode) -> URL? {
        switch mode {
        case .systemDefault:
            return nil
        case .matchBuiltinMac:
            if let builtinURL = builtinMacICCProfileURL() {
                return builtinURL
            }
            return firstExistingFile([
                "/System/Library/ColorSync/Profiles/Display P3.icc",
                "/Library/ColorSync/Profiles/Displays/Color LCD.icc"
            ])
        case .displayP3:
            return firstExistingFile([
                "/System/Library/ColorSync/Profiles/Display P3.icc"
            ])
        case .sRGB:
            return firstExistingFile([
                "/System/Library/ColorSync/Profiles/sRGB Profile.icc"
            ])
        case .rec709:
            return firstExistingFile([
                "/System/Library/ColorSync/Profiles/ITU-709.icc",
                "/System/Library/ColorSync/Profiles/Generic RGB Profile.icc"
            ])
        }
    }

    private func firstExistingFile(_ paths: [String]) -> URL? {
        for path in paths where FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private func builtinMacICCProfileURL() -> URL? {
        guard let builtin = BrightnessManager.shared.availableDisplays().first(where: { $0.isBuiltin }) else {
            return nil
        }
        return activeICCProfileURL(for: builtin.id)
    }

    private func activeICCProfileURL(for displayID: CGDirectDisplayID) -> URL? {
        guard let uuidUnmanaged = CGDisplayCreateUUIDFromDisplayID(displayID) else { return nil }
        let uuid = uuidUnmanaged.takeRetainedValue()
        let deviceClass = kColorSyncDisplayDeviceClass.takeUnretainedValue()
        guard let infoUnmanaged = ColorSyncDeviceCopyDeviceInfo(deviceClass, uuid) else { return nil }
        let info = infoUnmanaged.takeRetainedValue() as NSDictionary

        let defaultProfileKey = kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String
        if let customProfiles = info[kColorSyncCustomProfiles.takeUnretainedValue() as String] as? NSDictionary,
           let url = customProfiles[defaultProfileKey] as? URL {
            return url
        }
        if let factoryProfiles = info[kColorSyncFactoryProfiles.takeUnretainedValue() as String] as? NSDictionary,
           let factoryEntry = factoryProfiles[defaultProfileKey] as? NSDictionary,
           let url = factoryEntry[kColorSyncDeviceProfileURL.takeUnretainedValue() as String] as? URL {
            return url
        }
        return nil
    }

    func refreshICCName(for displayID: CGDirectDisplayID) {
        if let url = activeICCProfileURL(for: displayID) {
            currentICCNameByDisplay[displayID] = url.deletingPathExtension().lastPathComponent
        } else {
            currentICCNameByDisplay[displayID] = loc("System Default")
        }
    }

    // MARK: - Display Plug-in & Wake Observers (Loop-Safe)

    private func currentConnectedDisplayIDs() -> Set<CGDirectDisplayID> {
        Set(NSScreen.screens.compactMap {
            $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        })
    }

    private func setupObservers() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let nowIDs = self.currentConnectedDisplayIDs()
                let topologyChanged = (nowIDs != self.lastKnownDisplayIDs)
                self.lastKnownDisplayIDs = nowIDs

                // Ignore self-triggered ColorSync/LUT notifications when no display was plugged or unplugged
                guard topologyChanged else { return }
                guard Date().timeIntervalSince(self.lastColorSyncWriteAt) > 1.5 else { return }
                self.scheduleReapplyAll(delay: 0.8, updateICC: true)
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                // On wake, macOS resets LUTs; re-apply LUT cleanly without triggering ColorSync redraws unless needed
                self?.scheduleReapplyAll(delay: 1.2, updateICC: false)
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleReapplyAll(delay: 1.0, updateICC: false)
            }
        }
    }

    private func scheduleReapplyAll(delay: Double, updateICC: Bool) {
        reapplyTask?.cancel()
        reapplyTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            self?.reapplyAllConnectedDisplays(updateICC: updateICC)
        }
    }
}
