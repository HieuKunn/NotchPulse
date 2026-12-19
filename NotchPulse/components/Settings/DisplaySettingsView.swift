import AppKit
import Defaults
import SwiftUI

struct DisplaySettingsView: View {
    @Environment(\.settingsHighlightedId) private var highlightedId
    @Default(.enableDisplayHub) var enableDisplayHub
    @Default(.enableBrightnessKeyControl) var enableBrightnessKeyControl
    @Default(.autoMatchExternalDisplayColor) var autoMatchExternalDisplayColor

    @ObservedObject var brightnessManager = BrightnessManager.shared
    @ObservedObject var colorManager = DisplayColorManager.shared

    @State private var selectedDisplayID: CGDirectDisplayID = 0
    @State private var showRGBChannels: Bool = false

    private var displays: [DisplayTarget] {
        brightnessManager.availableDisplays()
    }

    private var selectedTarget: DisplayTarget? {
        if let found = displays.first(where: { $0.id == selectedDisplayID }) {
            return found
        }
        return displays.first(where: { !$0.isBuiltin && !$0.isSidecarOrVirtual }) ?? displays.first
    }

    var body: some View {
        Form {
            // MARK: - General Controls
            Section(header: Text(loc("Display Control"))) {
                Toggle(isOn: $enableDisplayHub) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(loc("Enable Display Hub"))
                            .font(.headline)
                        Text(loc("Hardware DDC/CI brightness control for external monitors directly from the Notch."))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)

                Toggle(isOn: $enableBrightnessKeyControl) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(loc("Intercept Brightness Keys (F1 / F2)"))
                            .font(.body)
                        Text(loc("Turn off if you prefer macOS or another display app to handle brightness keys."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)

                Toggle(isOn: $autoMatchExternalDisplayColor) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(loc("Auto-Apply Reference to New External Displays"))
                            .font(.body)
                        Text(loc("Automatically apply your saved Reference Standard (or Clean Match) when plugging in a new external monitor."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
            }
            .id("display_hub")
            .searchHighlight(highlightedId == "display_hub")

            // MARK: - Connected Displays Selector
            Section(header: Text(loc("Connected Displays")).id("display_monitors")) {
                ForEach(displays) { target in
                    let isSelected = target.id == selectedTarget?.id
                    let prof = colorManager.profile(for: target.id)
                    let iccName = colorManager.currentICCNameByDisplay[target.id]

                    Button {
                        selectedDisplayID = target.id
                        colorManager.refreshICCName(for: target.id)
                        if !target.isBuiltin && !target.isSidecarOrVirtual {
                            colorManager.loadHardwareContrast(for: target.id)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: iconName(for: target))
                                .foregroundStyle(isSelected ? Color.effectiveAccent : .secondary)
                                .frame(width: 20)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(target.localizedName)
                                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                    .foregroundStyle(.primary)

                                HStack(spacing: 6) {
                                    Text(displayKindLabel(for: target))
                                    if let iccName, !iccName.isEmpty {
                                        Text("·")
                                        Text(iccName)
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }

                            Spacer()

                            if prof.isEnabled {
                                Text(prof.preset.title)
                                    .font(.caption)
                                    .foregroundStyle(Color.effectiveAccent)
                                    .lineLimit(1)
                            }

                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isSelected ? AnyShapeStyle(Color.effectiveAccent) : AnyShapeStyle(.tertiary))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .id("display_monitors")
            .searchHighlight(highlightedId == "display_monitors")

            // MARK: - Per-Display Calibration & Brightness
            if let target = selectedTarget {
                let profile = colorManager.profile(for: target.id)

                Section(header: Text("\(target.localizedName) — \(loc("Brightness & Hardware"))")) {
                    // Brightness Slider
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label(loc("Brightness"), systemImage: "sun.max")
                                .font(.subheadline)
                            Spacer()
                            Text("\(Int(round(brightnessManager.brightness(for: target.id) * 100)))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(brightnessManager.brightness(for: target.id)) },
                                set: { brightnessManager.setBrightness(for: target.id, value: Float($0)) }
                            ),
                            in: 0.0...1.0
                        )
                    }

                    // Software Brightness (Gamma LUT) toggle for external monitors that lock/ignore hardware DDC
                    if !target.isBuiltin {
                        Toggle(isOn: Binding(
                            get: { profile.useSoftwareBrightness || target.isSidecarOrVirtual },
                            set: { useSW in
                                var updated = profile
                                updated.useSoftwareBrightness = useSW
                                colorManager.updateProfile(updated, for: target.id, applyICC: false)
                                if useSW {
                                    colorManager.setSoftwareBrightness(brightnessManager.brightness(for: target.id), for: target.id)
                                } else {
                                    colorManager.clearSoftwareBrightness(for: target.id)
                                }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(loc("Software Brightness (Gamma LUT)"))
                                    .font(.subheadline)
                                Text(loc("Smoothly adjusts brightness via GPU color table when the monitor or HDMI adapter blocks hardware DDC."))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .toggleStyle(.switch)
                        .disabled(target.isSidecarOrVirtual)
                    }

                    // Hardware DDC Contrast for external physical displays
                    if !target.isBuiltin && !target.isSidecarOrVirtual {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Label(loc("Hardware Contrast (DDC)"), systemImage: "circle.lefthalf.filled")
                                    .font(.subheadline)
                                Spacer()
                                if let hwContrast = colorManager.hardwareContrastCache[target.id] {
                                    Text("\(Int(round(hwContrast * 100)))%")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text(loc("Auto"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Slider(
                                value: Binding(
                                    get: { Double(colorManager.hardwareContrastCache[target.id] ?? 0.5) },
                                    set: { colorManager.setHardwareContrast(Float($0), for: target.id) }
                                ),
                                in: 0.0...1.0
                            )
                        }
                    }
                }

                Section(header: Text("\(target.localizedName) — \(loc("Color & Anti-Haze Calibration"))").id("display_features")) {
                    Toggle(isOn: Binding(
                        get: { profile.isEnabled },
                        set: { enabled in
                            var updated = profile
                            updated.isEnabled = enabled
                            if enabled && updated.preset == .systemDefault && updated.isLUTNeutral && updated.iccMode == .systemDefault {
                                updated = DisplayColorProfile.forPreset(.macMatch)
                            }
                            colorManager.updateProfile(updated, for: target.id, applyICC: true)
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(loc("Enable Color Calibration"))
                                .font(.headline)
                            Text(loc("Fixes hazy/washed-out gray blacks and matches colors to your Mac display."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.switch)

                    // Preset Picker
                    Picker(loc("Color Preset"), selection: Binding(
                        get: { profile.isEnabled ? profile.preset : .systemDefault },
                        set: { newPreset in
                            colorManager.applyPreset(newPreset, for: target.id)
                        }
                    )) {
                        ForEach(DisplayColorPreset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }

                    Text((profile.isEnabled ? profile.preset : .systemDefault).subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    // ColorSync ICC Profile Picker
                    Picker(loc("ColorSync ICC Profile"), selection: Binding(
                        get: { profile.iccMode },
                        set: { newICC in
                            var updated = profile
                            updated.isEnabled = true
                            updated.iccMode = newICC
                            if updated.preset == .systemDefault {
                                updated.preset = .custom
                            }
                            colorManager.updateProfile(updated, for: target.id, applyICC: true)
                        }
                    )) {
                        ForEach(DisplayICCMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }

                    // Anti-Haze / Full-Range RGB Toggle
                    Toggle(isOn: Binding(
                        get: { profile.antiHazeFullRange },
                        set: { newVal in
                            updateCustomSlider(for: target.id, base: profile) {
                                $0.antiHazeFullRange = newVal
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(loc("Anti-Haze (Full-Range RGB Fix)"))
                                .font(.subheadline.weight(.medium))
                            Text(loc("Eliminates milky/foggy gray blacks caused by Limited-RGB or YPbPr HDMI output."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.switch)

                    // Black Level (Anti-Haze)
                    calibrationSlider(
                        title: loc("Black Level (Anti-Haze)"),
                        icon: "moon.fill",
                        valueText: "\(Int(round(profile.blackLevel * 100)))%",
                        value: Binding(
                            get: { profile.blackLevel },
                            set: { v in updateCustomSlider(for: target.id, base: profile) { $0.blackLevel = v } }
                        ),
                        range: 0.0...0.10
                    )

                    // Gamma
                    calibrationSlider(
                        title: loc("Gamma"),
                        icon: "waveform.path.ecg",
                        valueText: String(format: "%.2f", profile.gamma),
                        value: Binding(
                            get: { profile.gamma },
                            set: { v in updateCustomSlider(for: target.id, base: profile) { $0.gamma = v } }
                        ),
                        range: 0.70...1.40
                    )

                    // Software Contrast
                    calibrationSlider(
                        title: loc("Contrast"),
                        icon: "contrast",
                        valueText: "\(Int(round(profile.contrast * 100)))%",
                        value: Binding(
                            get: { profile.contrast },
                            set: { v in updateCustomSlider(for: target.id, base: profile) { $0.contrast = v } }
                        ),
                        range: 0.70...1.35
                    )

                    // Warmth (Cool <-> Warm)
                    calibrationSlider(
                        title: loc("Color Temperature (Warmth)"),
                        icon: "thermometer.medium",
                        valueText: formattedSignedPercent(profile.warmth),
                        value: Binding(
                            get: { profile.warmth },
                            set: { v in updateCustomSlider(for: target.id, base: profile) { $0.warmth = v } }
                        ),
                        range: -1.0...1.0
                    )

                    // Tint (Green <-> Magenta)
                    calibrationSlider(
                        title: loc("Tint (Green ↔ Magenta)"),
                        icon: "eyedropper.halffull",
                        valueText: formattedSignedPercent(profile.tint),
                        value: Binding(
                            get: { profile.tint },
                            set: { v in updateCustomSlider(for: target.id, base: profile) { $0.tint = v } }
                        ),
                        range: -1.0...1.0
                    )

                    // Fine RGB Channel Gains
                    DisclosureGroup(loc("Fine RGB Channels"), isExpanded: $showRGBChannels) {
                        VStack(spacing: 12) {
                            calibrationSlider(
                                title: loc("Red Gain"),
                                icon: "r.circle",
                                valueText: "\(Int(round(profile.redGain * 100)))%",
                                value: Binding(
                                    get: { profile.redGain },
                                    set: { v in updateCustomSlider(for: target.id, base: profile) { $0.redGain = v } }
                                ),
                                range: 0.50...1.00
                            )
                            calibrationSlider(
                                title: loc("Green Gain"),
                                icon: "g.circle",
                                valueText: "\(Int(round(profile.greenGain * 100)))%",
                                value: Binding(
                                    get: { profile.greenGain },
                                    set: { v in updateCustomSlider(for: target.id, base: profile) { $0.greenGain = v } }
                                ),
                                range: 0.50...1.00
                            )
                            calibrationSlider(
                                title: loc("Blue Gain"),
                                icon: "b.circle",
                                valueText: "\(Int(round(profile.blueGain * 100)))%",
                                value: Binding(
                                    get: { profile.blueGain },
                                    set: { v in updateCustomSlider(for: target.id, base: profile) { $0.blueGain = v } }
                                ),
                                range: 0.50...1.00
                            )
                        }
                        .padding(.top, 6)
                    }

                    // Reference Standard Controls (Manual-first calibration workflow)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label(loc("Reference Calibration Standard"), systemImage: "scope")
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            if let ref = colorManager.referenceProfile {
                                Text("\(ref.iccMode.title)")
                                    .font(.caption)
                                    .foregroundStyle(Color.effectiveAccent)
                                    .lineLimit(1)
                            } else {
                                Text(loc("Not Saved"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Text(loc("Manually tune any display (Mac or external) until it looks right, save it as your Reference Standard, then apply it to other monitors."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 8) {
                            Button {
                                colorManager.saveAsReferenceStandard(from: target.id)
                            } label: {
                                Label(loc("Save as Reference"), systemImage: "bookmark.fill")
                            }
                            .buttonStyle(.borderedProminent)

                            if colorManager.referenceProfile != nil {
                                Button {
                                    colorManager.applyReferenceStandard(to: target.id)
                                } label: {
                                    Label(loc("Apply Reference"), systemImage: "wand.and.stars")
                                }
                                .buttonStyle(.bordered)
                            }

                            Spacer()

                            Button(role: .destructive) {
                                colorManager.resetDisplay(target.id)
                            } label: {
                                Label(loc("Reset Display"), systemImage: "arrow.counterclockwise")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(.top, 4)
                }
                .id("display_features")
                .searchHighlight(highlightedId == "display_features")
            }
        }
        .formStyle(.grouped)
        .tint(.effectiveAccent)
        .onAppear {
            if selectedDisplayID == 0, let initial = selectedTarget {
                selectedDisplayID = initial.id
            }
            for target in displays {
                colorManager.refreshICCName(for: target.id)
                if !target.isBuiltin && !target.isSidecarOrVirtual {
                    colorManager.loadHardwareContrast(for: target.id)
                }
            }
        }
    }

    // MARK: - Helpers

    private func updateCustomSlider(
        for displayID: CGDirectDisplayID,
        base: DisplayColorProfile,
        mutate: (inout DisplayColorProfile) -> Void
    ) {
        var updated = base
        updated.isEnabled = true
        updated.preset = .custom
        mutate(&updated)
        colorManager.updateProfile(updated, for: displayID, applyICC: false)
    }

    @ViewBuilder
    private func calibrationSlider(
        title: String,
        icon: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(title, systemImage: icon)
                    .font(.subheadline)
                Spacer()
                Text(valueText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
        }
    }

    private func formattedSignedPercent(_ value: Double) -> String {
        let pct = Int(round(value * 100))
        if pct > 0 { return "+\(pct)%" }
        return "\(pct)%"
    }

    private func iconName(for target: DisplayTarget) -> String {
        if target.isBuiltin { return "laptopcomputer" }
        if target.isSidecarOrVirtual { return "ipad.and.iphone" }
        return "display"
    }

    private func displayKindLabel(for target: DisplayTarget) -> String {
        if target.isBuiltin { return loc("Retina") }
        if target.isSidecarOrVirtual { return loc("Virtual / Sidecar") }
        return loc("Hardware DDC")
    }
}
