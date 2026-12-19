//
//  DisplayColorManager.swift
//  NotchPulse
//
//  Native macOS display color calibration, ColorSync ICC profile switching,
//  anti-haze (Full-Range RGB / Black Level) LUT engine, and hardware DDC contrast.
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
        case .macMatch: return loc("Match Mac (Vivid & Deep Black)")
        case .antiHaze: return loc("Anti-Haze (Fix Gray / Washed-Out)")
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
            return loc("Matches MacBook Retina punch with Display P3 ICC, deep blacks, and balanced warmth.")
        case .antiHaze:
            return loc("Removes milky/grayish Limited-RGB or YPbPr haze and restores crisp contrast.")
        case .cinemaWarm:
            return loc("Warmer D65 tone with rich shadow depth for night work and video.")
        case .crispCool:
            return loc("Slightly cooler white point with sharp midtone contrast.")
        case .custom:
            return loc("Your custom fine-tuned calibration for this display.")
        }
    }
}

enum DisplayICCMode: String, Codable, CaseIterable, Identifiable {
    case systemDefault
    case matchBuiltinMac
    case displayP3
    case sRGB
    case rec709

    var id: String { rawValue }

    var title: String {
        switch self {
        case .systemDefault: return loc("System Default (EDID)")
        case .matchBuiltinMac: return loc("Match Built-in Mac Profile")
        case .displayP3: return loc("Display P3")
        case .sRGB: return loc("sRGB IEC61966-2.1")
        case .rec709: return loc("Rec. 709 (ITU-709)")
        }
    }
}

struct DisplayColorProfile: Codable, Equatable {
    var isEnabled: Bool = false
    var preset: DisplayColorPreset = .systemDefault
    var iccMode: DisplayICCMode = .systemDefault

    /// Compensates for Limited Range RGB (16-235) / YPbPr haze on external monitors
    var antiHazeFullRange: Bool = false
    /// Additional black floor crush (0.0 ... 0.25) to eliminate gray/foggy shadows
    var blackLevel: Double = 0.0
    /// Gamma exponent multiplier (0.70 ... 1.50; > 1.0 deepens contrast/richness)
    var gamma: Double = 1.0
    /// Midtone contrast multiplier (0.60 ... 1.50)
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
                iccMode: .matchBuiltinMac,
                antiHazeFullRange: true,
                blackLevel: 0.03,
                gamma: 1.08,
                contrast: 1.06,
                warmth: 0.04,
                tint: 0.0,
                redGain: 1.0,
                greenGain: 1.0,
                blueGain: 1.0
            )
        case .antiHaze:
            return DisplayColorProfile(
                isEnabled: true,
                preset: .antiHaze,
                iccMode: .displayP3,
                antiHazeFullRange: true,
                blackLevel: 0.06,
                gamma: 1.12,
                contrast: 1.10,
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
                antiHazeFullRange: true,
                blackLevel: 0.04,
                gamma: 1.10,
                contrast: 1.05,
                warmth: 0.22,
                tint: 0.0,
                redGain: 1.0,
                greenGain: 0.99,
                blueGain: 0.96
            )
        case .crispCool:
            return DisplayColorProfile(
                isEnabled: true,
                preset: .crispCool,
                iccMode: .sRGB,
                antiHazeFullRange: true,
                blackLevel: 0.03,
                gamma: 1.06,
                contrast: 1.08,
                warmth: -0.14,
                tint: 0.0,
                redGain: 0.98,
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
    @Published private(set) var hardwareContrastCache: [CGDirectDisplayID: Float] = [:]
    @Published private(set) var currentICCNameByDisplay: [CGDirectDisplayID: String] = [:]
    @Published private(set) var softwareBrightnessByDisplay: [CGDirectDisplayID: Float] = [:]

    private let client = XPCHelperClient.shared
    private var pendingContrastWrites: [CGDirectDisplayID: Float] = [:]
    private var activeContrastTasks: [CGDirectDisplayID: Task<Void, Never>] = [:]
    private var reapplyTask: Task<Void, Never>?

    private init() {
        loadSavedProfiles()
        setupObservers()
        scheduleReapplyAll(delays: [0.4, 1.8])
    }

    // MARK: - Persistence

    private func loadSavedProfiles() {
        let data = Defaults[.savedDisplayColorProfilesData]
        guard !data.isEmpty,
              let decoded = try? JSONDecoder().decode([String: DisplayColorProfile].self, from: data) else {
            return
        }
        profilesByKey = decoded
    }

    private func persistProfiles() {
        if let encoded = try? JSONEncoder().encode(profilesByKey) {
            Defaults[.savedDisplayColorProfilesData] = encoded
        }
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
        // Keep a safe 12% minimum luminance floor so software dimming can never black out a screen
        let effectiveGain: Float = 0.12 + clamped * 0.88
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

    func reapplyAllConnectedDisplays(autoMatchNewExternal: Bool = Defaults[.autoMatchExternalDisplayColor]) {
        let displays = BrightnessManager.shared.availableDisplays()
        for target in displays {
            if hasSavedProfile(for: target.id) {
                let p = profile(for: target.id)
                if p.useSoftwareBrightness, let savedB = BrightnessManager.savedBrightness(for: target.id) {
                    softwareBrightnessByDisplay[target.id] = 0.12 + max(0.0, min(1.0, savedB)) * 0.88
                }
                apply(profile: p, to: target.id, updateICC: true)
            } else if autoMatchNewExternal && !target.isBuiltin && !target.isSidecarOrVirtual {
                let macMatch = DisplayColorProfile.forPreset(.macMatch)
                updateProfile(macMatch, for: target.id, applyICC: true)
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

    // MARK: - 256-Entry RGB Transfer Table (Anti-Haze / Gamma / Contrast / White Point)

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

        // Compute channel multipliers from warmth, tint, and explicit RGB gains
        let warmth = max(-1.0, min(1.0, profile.warmth))
        let tint = max(-1.0, min(1.0, profile.tint))

        // Warmth: positive warms (slightly reduces blue & a touch of green), negative cools (slightly reduces red)
        let warmR = warmth < 0 ? (1.0 + warmth * 0.16) : 1.0
        let warmG = warmth > 0 ? (1.0 - warmth * 0.05) : (1.0 + warmth * 0.04)
        let warmB = warmth > 0 ? (1.0 - warmth * 0.22) : 1.0

        // Tint: positive adds magenta (reduces green), negative adds green (reduces red & blue slightly)
        let tintR = tint < 0 ? (1.0 + tint * 0.10) : 1.0
        let tintG = tint > 0 ? (1.0 - tint * 0.14) : 1.0
        let tintB = tint < 0 ? (1.0 + tint * 0.10) : 1.0

        let rGain = max(0.05, min(1.0, profile.redGain * warmR * tintR * brightnessGain))
        let gGain = max(0.05, min(1.0, profile.greenGain * warmG * tintG * brightnessGain))
        let bGain = max(0.05, min(1.0, profile.blueGain * warmB * tintB * brightnessGain))

        // Anti-haze Limited-RGB (16..235) black/white expansion + user black-level crush
        let baseBlackFloor = profile.antiHazeFullRange ? (14.0 / 255.0) : 0.0
        let totalBlackFloor = min(0.32, baseBlackFloor + max(0.0, min(0.25, profile.blackLevel)))
        let whiteCeiling = profile.antiHazeFullRange ? (246.0 / 255.0) : 1.0
        let span = max(0.2, whiteCeiling - totalBlackFloor)

        let gammaExp = max(0.5, min(2.0, profile.gamma))
        let contrast = max(0.5, min(1.6, profile.contrast))

        for i in 0..<count {
            let x = Double(i) / Double(count - 1)

            // 1. Expand Limited-RGB / remove gray haze floor
            var v = (x - totalBlackFloor) / span
            v = max(0.0, min(1.0, v))

            // 2. Gamma curve (> 1.0 deepens midtones/shadows to match MacBook Retina richness)
            if v > 0.0 {
                v = pow(v, gammaExp)
            }

            // 3. Smooth S-curve contrast around 0.5 midpoint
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

    // MARK: - ColorSync ICC Profile Engine

    private func setCustomICCProfile(mode: DisplayICCMode, for displayID: CGDirectDisplayID) {
        guard let uuidUnmanaged = CGDisplayCreateUUIDFromDisplayID(displayID) else { return }
        let uuid = uuidUnmanaged.takeRetainedValue()
        let deviceClass = kColorSyncDisplayDeviceClass.takeUnretainedValue()
        let defaultScope = kColorSyncDeviceDefaultProfileID.takeUnretainedValue()

        if mode == .systemDefault {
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
        var dict: [CFString: Any] = [
            defaultScope: targetURL as CFURL,
            "HDMI HD" as CFString: targetURL as CFURL
        ]
        for factoryKey in factoryProfileKeys(for: uuid) {
            dict[factoryKey as CFString] = targetURL as CFURL
        }
        ColorSyncDeviceSetCustomProfiles(deviceClass, uuid, dict as CFDictionary)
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

    // MARK: - Display Plug-in & Wake Observers

    private func setupObservers() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleReapplyAll(delays: [0.6, 2.0])
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleReapplyAll(delays: [1.0, 2.8])
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleReapplyAll(delays: [0.8, 2.4])
            }
        }
    }

    private func scheduleReapplyAll(delays: [Double]) {
        reapplyTask?.cancel()
        reapplyTask = Task { @MainActor [weak self] in
            var previous: Double = 0
            for target in delays {
                let delta = max(0, target - previous)
                previous = target
                if delta > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delta * 1_000_000_000))
                }
                guard !Task.isCancelled else { return }
                self?.reapplyAllConnectedDisplays()
            }
        }
    }
}
