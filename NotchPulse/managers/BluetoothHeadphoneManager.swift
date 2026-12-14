import AppKit
import CoreAudio
import CoreBluetooth
import Defaults
import Foundation
import IOBluetooth
import IOKit.ps

final class BluetoothHeadphoneManager: NSObject {
    static let shared = BluetoothHeadphoneManager()

    private typealias BatteryGetter = @convention(c) (AnyObject, Selector) -> UInt8

    private static var cachedProfilerData: [[String: [String: Any]]]? = nil
    private static var lastProfilerQuery: Date = .distantPast

    private var connectNotification: IOBluetoothUserNotification?
    private var permissionCentralManager: CBCentralManager?
    private var lastTriggerTime: Date = .distantPast
    private var lastConnectedDeviceAddress: String = ""
    private var lastAnnouncedDeviceName: String = ""
    private var lastAnnouncedBatteryPercent: Int = -1
    private var lastAnnouncedTime: Date = .distantPast
    private var isAudioListenerSetup = false

    override init() {
        super.init()
        Task { @MainActor [weak self] in
            self?.setupListeners()
        }
    }

    @MainActor
    func setupListeners() {
        // 1. CoreAudio output listener needs no Bluetooth TCC prompt
        setupCoreAudioOutputListener()

        // 2. Register IOBluetooth connect events silently when already authorized (or if HUD is enabled post-onboarding)
        if CBManager.authorization == .allowedAlways {
            ensureBluetoothNotificationsRegistered()
        }
    }

    @MainActor
    func ensureBluetoothNotificationsRegistered() {
        guard connectNotification == nil else { return }
        guard CBManager.authorization != .denied && CBManager.authorization != .restricted else { return }
        connectNotification = IOBluetoothDevice.register(
            forConnectNotifications: self,
            selector: #selector(deviceConnectedNotification(_:device:))
        )
    }

    @objc private func deviceConnectedNotification(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        let name = device.nameOrAddress ?? "Headphones"
        let address = device.addressString ?? ""

        // Reset stale profiler cache on fresh device connection
        Self.cachedProfilerData = nil
        
        // Automatically detect ANY Bluetooth audio device using standard Bluetooth SIG Class of Device & SDP Audio Profiles
        // (never misclassifies Bluetooth mice/gamepads where minor==1/2 under major==5, and works for every brand/custom device name).
        let isAudio = Self.isBluetoothAudioDevice(device)
        guard isAudio else { return }

        // Debounce if same device triggered within 3 seconds
        if address == lastConnectedDeviceAddress && Date().timeIntervalSince(lastTriggerTime) < 3.0 {
            return
        }

        lastConnectedDeviceAddress = address
        lastTriggerTime = Date()

        Task {
            await self.checkAndDisplayBatteryHUD(forDeviceNamed: name, address: address)
        }
    }

    /// Evaluates Bluetooth SIG Class of Device (Major Device Class, Audio Service Class bit)
    /// and SDP Service UUIDs (A2DP Audio Sink `0x110B`, Headset `0x1108`, Handsfree `0x111E`)
    /// so every Bluetooth headphone, earbud, or speaker is detected automatically regardless of brand or user-renamed title.
    private static func isBluetoothAudioDevice(_ device: IOBluetoothDevice) -> Bool {
        if Int(device.deviceClassMajor) == kBluetoothDeviceClassMajorAudio {
            return true
        }
        if (Int(device.serviceClassMajor) & kBluetoothServiceClassMajorAudio) != 0 {
            return true
        }
        if device.isHandsFreeDevice || device.isHandsFreeAudioGateway {
            return true
        }
        let audioSDPUUID16s: [BluetoothSDPUUID16] = [0x110B, 0x1108, 0x111E, 0x110D]
        for uuid16 in audioSDPUUID16s {
            if let sdpUUID = IOBluetoothSDPUUID(uuid16: uuid16),
               device.getServiceRecord(for: sdpUUID) != nil {
                return true
            }
        }
        return false
    }

    private func setupCoreAudioOutputListener() {
        guard !isAudioListenerSetup else { return }
        isAudioListenerSetup = true

        var defaultOutputDevicePropertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultOutputDevicePropertyAddress,
            DispatchQueue.main
        ) { [weak self] _, _ in
            self?.handleDefaultOutputDeviceChanged()
        }
    }

    private func handleDefaultOutputDeviceChanged() {
        // Query active output device
        var defaultDeviceID = AudioObjectID(0)
        var propertySize = UInt32(MemoryLayout<AudioObjectID>.size)
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &propertySize,
            &defaultDeviceID
        ) == noErr, defaultDeviceID != 0 else { return }

        // Check if transport type is Bluetooth
        var transportType: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        var transportAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        if AudioObjectGetPropertyData(
            defaultDeviceID,
            &transportAddress,
            0,
            nil,
            &transportSize,
            &transportType
        ) == noErr {
            // kAudioDeviceTransportTypeBluetooth = 0x626c7565 ('blue'), kAudioDeviceTransportTypeBluetoothLE = 0x626c6520 ('ble ')
            if transportType == 0x626c7565 || transportType == 0x626c6520 {
                // Get device name safely via Unmanaged<CFString> (+1 retained per CoreAudio contract)
                var nameUnmanaged: Unmanaged<CFString>?
                var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
                var nameAddress = AudioObjectPropertyAddress(
                    mSelector: kAudioObjectPropertyName,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                if AudioObjectGetPropertyData(
                    defaultDeviceID,
                    &nameAddress,
                    0,
                    nil,
                    &nameSize,
                    &nameUnmanaged
                ) == noErr, let cfName = nameUnmanaged?.takeRetainedValue() {
                    let deviceName = cfName as String
                    if Date().timeIntervalSince(self.lastTriggerTime) >= 3.0 {
                        self.lastTriggerTime = Date()
                        Self.cachedProfilerData = nil
                        Task {
                            await self.checkAndDisplayBatteryHUD(forDeviceNamed: deviceName, address: "")
                        }
                    }
                }
            }
        }
    }

    @MainActor
    func checkAndDisplayBatteryHUD(forDeviceNamed targetName: String, address: String) async {
        guard Defaults[.hudReplacement] || Defaults[.inlineHUD] else { return }

        // Retry up to 4 times over ~1.2s to accommodate Bluetooth driver telemetry sync
        var batteryPercent: Int? = nil
        var icon: String = "headphones"

        for delay in [150, 250, 350, 450] {
            let (bat, ic) = fetchLiveBattery(forDeviceNamed: targetName, targetAddress: address)
            icon = ic
            if let b = bat {
                batteryPercent = b
                break
            }
            try? await Task.sleep(for: .milliseconds(delay))
        }

        // Secondary fallback to system_profiler if IOBluetooth selector is not populated yet
        if batteryPercent == nil {
            let (bat, ic) = await fetchSystemProfilerBattery(forDeviceNamed: targetName, targetAddress: address)
            if let b = bat {
                batteryPercent = b
                icon = ic
            }
        }

        // CRITICAL FIX: If battery telemetry is unavailable, NEVER display fake 100%!
        guard let batteryVal = batteryPercent else { return }

        // Debounce repeated identical announcements or jittery battery fluctuations
        let isSameDevice = (targetName == lastAnnouncedDeviceName)
        let prevLevel = isSameDevice ? lastAnnouncedBatteryPercent : nil
        let shouldAnnounce = Self.shouldAnnounceBattery(
            previousLevel: prevLevel,
            newLevel: batteryVal,
            lastAnnouncedAt: lastAnnouncedTime
        )
        guard shouldAnnounce else { return }

        lastAnnouncedDeviceName = targetName
        lastAnnouncedBatteryPercent = batteryVal
        lastAnnouncedTime = Date()

        let normalizedValue = max(0.01, min(1.0, CGFloat(batteryVal) / 100.0))
        NotchPulseViewCoordinator.shared.toggleSneakPeek(
            status: true,
            type: .battery,
            duration: 3.0,
            value: normalizedValue,
            icon: icon
        )

        if Defaults[.enableHaptics] {
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        }
    }

    /// Public synchronous battery percentage query for UI display (e.g., Audio Hub list)
    func getBatteryPercentage(forDeviceNamed targetName: String, targetAddress: String = "") -> Int? {
        let (bat, _) = fetchLiveBattery(forDeviceNamed: targetName, targetAddress: targetAddress)
        return bat
    }

    /// Fast synchronous live battery fetching via IOBluetooth in-memory selectors and IOKit
    func fetchLiveBattery(forDeviceNamed name: String, targetAddress: String = "") -> (battery: Int?, icon: String) {
        let lowerName = name.lowercased()
        let icon: String
        if lowerName.contains("pro") {
            icon = "airpodspro"
        } else if lowerName.contains("max") {
            icon = "airpodsmax"
        } else if lowerName.contains("airpod") || lowerName.contains("airplus") {
            icon = "airpods"
        } else {
            icon = "headphones"
        }

        // 1. Direct IOBluetoothDevice selectors (only query when authorized so passive reads never ambush TCC)
        var matchedDevice: IOBluetoothDevice? = nil
        if CBManager.authorization == .allowedAlways {
            if !targetAddress.isEmpty, let dev = IOBluetoothDevice(addressString: targetAddress) {
                matchedDevice = dev
            }
            if matchedDevice == nil, let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] {
                matchedDevice = paired.first { dev in
                    let devName = (dev.nameOrAddress ?? "").lowercased()
                    let devAddr = (dev.addressString ?? "").lowercased()
                    if !targetAddress.isEmpty && devAddr == targetAddress.lowercased() {
                        return true
                    }
                    return !lowerName.isEmpty && (devName.contains(lowerName) || lowerName.contains(devName))
                }
            }
        }

        if let device = matchedDevice {
            func readSelector(_ selName: String) -> Int? {
                let sel = Selector(selName)
                guard let method = class_getInstanceMethod(object_getClass(device), sel) else { return nil }
                let imp = method_getImplementation(method)
                let getter = unsafeBitCast(imp, to: BatteryGetter.self)
                let val = getter(device, sel)
                return (val > 0 && val <= 100) ? Int(val) : nil
            }

            let left = readSelector("batteryPercentLeft")
            let right = readSelector("batteryPercentRight")
            let single = readSelector("batteryPercentSingle")
            let combined = readSelector("batteryPercentCombined")
            let caseBat = readSelector("batteryPercentCase")

            // Dual earbuds logic:
            // If both earbuds are active, use min(left, right) so user is warned of lower pod
            if let l = left, let r = right {
                return (min(l, r), icon)
            }
            // If only one earbud is active in ear, return its exact percentage (never 0%!)
            if let l = left {
                return (l, icon)
            }
            if let r = right {
                return (r, icon)
            }
            // Single battery devices (AirPods Max, Beats Solo, Sony WH, etc.)
            if let s = single {
                return (s, icon)
            }
            if let c = combined {
                return (c, icon)
            }
            // If earbuds are idle in case, case battery can serve as fallback
            if let cb = caseBat {
                return (cb, icon)
            }
        }

        // 2. IOKit Power Sources
        if let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] {
            for source in sources {
                if let desc = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any],
                   let psName = desc["Name"] as? String,
                   let currentCap = desc["Current Capacity"] as? Int {
                    let lowerPS = psName.lowercased()
                    if (lowerPS.contains(lowerName) || lowerName.contains(lowerPS)) && currentCap > 0 && currentCap <= 100 {
                        return (currentCap, icon)
                    }
                }
            }
        }

        return (nil, icon)
    }

    /// Asynchronous system_profiler fallback parser
    private func fetchSystemProfilerBattery(forDeviceNamed name: String, targetAddress: String) async -> (Int?, String) {
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let lowerName = name.lowercased()
                let icon: String
                if lowerName.contains("pro") {
                    icon = "airpodspro"
                } else if lowerName.contains("max") {
                    icon = "airpodsmax"
                } else if lowerName.contains("airpod") || lowerName.contains("airplus") {
                    icon = "airpods"
                } else {
                    icon = "headphones"
                }

                let now = Date()
                var connectedDevices: [[String: [String: Any]]]? = nil

                if let cached = Self.cachedProfilerData, now.timeIntervalSince(Self.lastProfilerQuery) < 30.0 {
                    connectedDevices = cached
                } else {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
                    process.arguments = ["SPBluetoothDataType", "-json"]
                    let pipe = Pipe()
                    process.standardOutput = pipe
                    try? process.run()
                    process.waitUntilExit()

                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let spList = json["SPBluetoothDataType"] as? [[String: Any]],
                       let first = spList.first,
                       let connected = first["device_connected"] as? [[String: [String: Any]]] {
                        connectedDevices = connected
                        Self.cachedProfilerData = connected
                        Self.lastProfilerQuery = now
                    }
                }

                guard let connected = connectedDevices else {
                    continuation.resume(returning: (nil, icon))
                    return
                }

                for deviceDict in connected {
                    for (devName, props) in deviceDict {
                        let matchesName = name.isEmpty || devName.lowercased().contains(lowerName) || lowerName.contains(devName.lowercased())
                        let matchesAddr = !targetAddress.isEmpty && ((props["device_address"] as? String)?.lowercased() == targetAddress.lowercased())

                        if matchesName || matchesAddr {
                            var batteryVal: Int?
                            let leftVal = (props["device_batteryLevelLeft"] as? String).flatMap { Int($0.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)) }
                            let rightVal = (props["device_batteryLevelRight"] as? String).flatMap { Int($0.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)) }
                            let mainVal = (props["device_batteryLevelMain"] as? String).flatMap { Int($0.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)) }

                            if let l = leftVal, let r = rightVal, l > 0, r > 0 {
                                batteryVal = min(l, r)
                            } else if let l = leftVal, l > 0 {
                                batteryVal = l
                            } else if let r = rightVal, r > 0 {
                                batteryVal = r
                            } else if let m = mainVal, m > 0 {
                                batteryVal = m
                            }

                            if let battery = batteryVal, battery > 0 && battery <= 100 {
                                continuation.resume(returning: (battery, icon))
                                return
                            }
                        }
                    }
                }

                continuation.resume(returning: (nil, icon))
            }
        }
    }

    @MainActor
    func requestBluetoothAuthorizationIfNeeded() {
        let auth = CBManager.authorization
        if auth == .allowedAlways {
            ensureBluetoothNotificationsRegistered()
            PermissionsManager.shared.refreshBluetooth()
            return
        }
        guard auth == .notDetermined else {
            PermissionsManager.shared.openSystemSettings(for: .bluetooth)
            return
        }
        if permissionCentralManager == nil {
            permissionCentralManager = CBCentralManager(
                delegate: self,
                queue: .main,
                options: [CBCentralManagerOptionShowPowerAlertKey: false]
            )
        }
    }

    /// Pure helper determining whether headphone battery should trigger a HUD announcement.
    /// Significant battery changes (>= threshold) announce immediately; minor changes (< threshold)
    /// within minInterval are debounced to avoid fluttering HUD notifications.
    static func shouldAnnounceBattery(
        previousLevel: Int?,
        newLevel: Int,
        lastAnnouncedAt: Date,
        now: Date = Date(),
        minInterval: TimeInterval = 10.0,
        significantChangeThreshold: Int = 5
    ) -> Bool {
        guard let prev = previousLevel, prev >= 0 else {
            return true
        }

        let delta = abs(newLevel - prev)
        let elapsed = now.timeIntervalSince(lastAnnouncedAt)

        if delta >= significantChangeThreshold {
            return true
        }

        if elapsed < minInterval {
            return false
        }

        return delta > 0
    }
}

extension BluetoothHeadphoneManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        permissionCentralManager = nil
        Task { @MainActor in
            if CBManager.authorization == .allowedAlways {
                self.ensureBluetoothNotificationsRegistered()
            }
            PermissionsManager.shared.refreshBluetooth()
        }
    }
}
