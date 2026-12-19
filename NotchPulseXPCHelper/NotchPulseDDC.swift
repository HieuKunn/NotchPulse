//
//  NotchPulseDDC.swift
//  NotchPulseXPCHelper
//
//  A lightweight, robust DDC/CI engine for controlling external display brightness & volume
//  Adapted for NotchPulse from MonitorControl & VESA DDC specifications.
//

import Foundation
import AppKit
import CoreGraphics
import IOKit
#if canImport(IOKit.i2c)
import IOKit.i2c
#endif

// MARK: - Dynamic Private Framework Bridge (No Compile-Time Linker Dependencies)

private enum DynamicBridge {
    static let coreDisplayHandle: UnsafeMutableRawPointer? = {
        let paths = [
            "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay",
            "/System/Library/Frameworks/CoreDisplay.framework/Versions/Current/CoreDisplay"
        ]
        for p in paths {
            if let h = dlopen(p, RTLD_LAZY) { return h }
        }
        return nil
    }()

    static let ioKitHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)
    }()

    static let skyLightHandle: UnsafeMutableRawPointer? = {
        let paths = [
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/Current/SkyLight"
        ]
        for p in paths {
            if let h = dlopen(p, RTLD_LAZY) { return h }
        }
        return nil
    }()

    static func coreDisplayInfoDictionary(_ displayID: CGDirectDisplayID) -> NSDictionary? {
        guard let handle = coreDisplayHandle,
              let sym = dlsym(handle, "CoreDisplay_DisplayCreateInfoDictionary") else { return nil }
        typealias Fn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
        let fn = unsafeBitCast(sym, to: Fn.self)
        return fn(displayID)?.takeRetainedValue() as NSDictionary?
    }

    #if arch(arm64)
    static func createAVService(_ service: io_service_t) -> CFTypeRef? {
        guard let handle = ioKitHandle,
              let sym = dlsym(handle, "IOAVServiceCreateWithService") else { return nil }
        typealias Fn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
        let fn = unsafeBitCast(sym, to: Fn.self)
        return fn(kCFAllocatorDefault, service)?.takeRetainedValue()
    }

    static func writeI2C(service: CFTypeRef, chipAddress: UInt32, dataAddress: UInt32, buffer: UnsafeMutableRawPointer?, length: UInt32) -> IOReturn {
        guard let handle = ioKitHandle,
              let sym = dlsym(handle, "IOAVServiceWriteI2C") else { return kIOReturnUnsupported }
        typealias Fn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer?, UInt32) -> IOReturn
        let fn = unsafeBitCast(sym, to: Fn.self)
        return fn(service, chipAddress, dataAddress, buffer, length)
    }

    static func readI2C(service: CFTypeRef, chipAddress: UInt32, dataAddress: UInt32, buffer: UnsafeMutableRawPointer?, length: UInt32) -> IOReturn {
        guard let handle = ioKitHandle,
              let sym = dlsym(handle, "IOAVServiceReadI2C") else { return kIOReturnUnsupported }
        typealias Fn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer?, UInt32) -> IOReturn
        let fn = unsafeBitCast(sym, to: Fn.self)
        return fn(service, chipAddress, dataAddress, buffer, length)
    }
    #endif

    #if arch(x86_64)
    static func serviceForDisplayNumber(_ displayID: CGDirectDisplayID) -> io_service_t {
        guard let handle = skyLightHandle,
              let sym = dlsym(handle, "CGSServiceForDisplayNumber") else { return 0 }
        typealias Fn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<io_service_t>) -> Void
        let fn = unsafeBitCast(sym, to: Fn.self)
        var s: io_service_t = 0
        fn(displayID, &s)
        return s
    }
    #endif
}

// MARK: - NotchPulseDDC Engine

final class NotchPulseDDC {
    static let shared = NotchPulseDDC()

    private let ddcQueue = DispatchQueue(label: "com.notchpulse.ddc", qos: .userInitiated)
    
    // VCP Codes (VESA MCCS standard)
    enum VCP: UInt8 {
        case brightness = 0x10
        case contrast   = 0x12
        case volume     = 0x62
        case mute       = 0x8D
    }
    
    private let ddcDataAddress: UInt32 = 0x51
    
    private struct MaxValueKey: Hashable {
        let displayID: CGDirectDisplayID
        let vcp: UInt8
    }

    private var maxValueCache: [MaxValueKey: UInt16] = [:]
    private var brightnessWriteVerified: [CGDirectDisplayID: Bool] = [:]

    #if arch(arm64)
    struct DDCTransport {
        let service: CFTypeRef
        let chipAddress: UInt32
    }
    private var transportCache: [CGDirectDisplayID: DDCTransport] = [:]
    #endif

    private init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidateCache()
        }
    }

    func invalidateCache() {
        ddcQueue.async {
            self.maxValueCache.removeAll()
            self.brightnessWriteVerified.removeAll()
            #if arch(arm64)
            self.transportCache.removeAll()
            #endif
        }
    }

    func hasTransport(for displayID: CGDirectDisplayID) -> Bool {
        if CGDisplayIsBuiltin(displayID) != 0 {
            return false
        }
        return ddcQueue.sync {
            #if arch(arm64)
            return transportForDisplay(displayID: displayID) != nil
            #elseif arch(x86_64)
            return framebufferForDisplay(displayID: displayID) != nil
            #else
            return false
            #endif
        }
    }

    // MARK: - Public High-Level Controls

    static func setBrightness(_ value: Float, for displayID: CGDirectDisplayID) -> Bool {
        shared.writeNormalized(vcp: .brightness, value: value, displayID: displayID)
    }

    static func getBrightness(for displayID: CGDirectDisplayID) -> Float? {
        shared.readNormalized(vcp: .brightness, displayID: displayID)
    }

    static func setVolume(_ value: Float, for displayID: CGDirectDisplayID) -> Bool {
        shared.writeNormalized(vcp: .volume, value: value, displayID: displayID)
    }

    static func getVolume(for displayID: CGDirectDisplayID) -> Float? {
        shared.readNormalized(vcp: .volume, displayID: displayID)
    }

    static func setContrast(_ value: Float, for displayID: CGDirectDisplayID) -> Bool {
        shared.writeNormalized(vcp: .contrast, value: value, displayID: displayID)
    }

    static func getContrast(for displayID: CGDirectDisplayID) -> Float? {
        shared.readNormalized(vcp: .contrast, displayID: displayID)
    }

    // MARK: - Internal Read / Write Dispatcher

    private func writeNormalized(vcp: VCP, value: Float, displayID: CGDirectDisplayID) -> Bool {
        if CGDisplayIsBuiltin(displayID) != 0 {
            return false
        }
        let clamped = max(0.0, min(1.0, value))
        return ddcQueue.sync {
            if vcp == .brightness, brightnessWriteVerified[displayID] == false {
                return false
            }

            let key = MaxValueKey(displayID: displayID, vcp: vcp.rawValue)
            let maxVal: UInt16
            var preReadCurrent: UInt16?
            if let cached = maxValueCache[key], cached > 0 {
                maxVal = cached
            } else if let (cur, discoveredMax) = readOnQueue(command: vcp.rawValue, displayID: displayID), discoveredMax > 0 {
                maxValueCache[key] = discoveredMax
                maxVal = discoveredMax
                preReadCurrent = cur
            } else {
                maxVal = 100
            }
            let vcpValue = UInt16(round(clamped * Float(maxVal)))
            let ok = writeOnQueue(command: vcp.rawValue, value: vcpValue, displayID: displayID)
            guard ok else { return false }

            // On the first brightness write for a display, verify that the monitor firmware actually
            // accepted the value (some monitors/OSD modes ACK I2C writes with 0 but keep brightness locked).
            if vcp == .brightness && brightnessWriteVerified[displayID] == nil {
                let beforeVal: UInt16?
                if let pre = preReadCurrent {
                    beforeVal = pre
                } else {
                    beforeVal = nil
                }
                if beforeVal == nil || abs(Int(vcpValue) - Int(beforeVal!)) >= 2 {
                    usleep(120_000)
                    if let (afterCur, _) = readOnQueue(command: vcp.rawValue, displayID: displayID) {
                        let movedTowardTarget = abs(Int(afterCur) - Int(vcpValue)) <= 4
                        let changedFromBefore = (beforeVal == nil) ? movedTowardTarget : (afterCur != beforeVal)
                        if movedTowardTarget || changedFromBefore {
                            brightnessWriteVerified[displayID] = true
                        } else {
                            brightnessWriteVerified[displayID] = false
                            return false
                        }
                    } else {
                        // Monitor supports write-only DDC (no readback) — treat write as accepted
                        brightnessWriteVerified[displayID] = true
                    }
                }
            }

            return true
        }
    }

    private func readNormalized(vcp: VCP, displayID: CGDirectDisplayID) -> Float? {
        if CGDisplayIsBuiltin(displayID) != 0 {
            return nil
        }
        return ddcQueue.sync {
            guard let (current, maxVal) = readOnQueue(command: vcp.rawValue, displayID: displayID), maxVal > 0 else {
                return nil
            }
            maxValueCache[MaxValueKey(displayID: displayID, vcp: vcp.rawValue)] = maxVal
            return max(0.0, min(1.0, Float(current) / Float(maxVal)))
        }
    }

    func write(vcp: VCP, value: UInt16, displayID: CGDirectDisplayID) -> Bool {
        if CGDisplayIsBuiltin(displayID) != 0 {
            return false
        }
        return ddcQueue.sync {
            writeOnQueue(command: vcp.rawValue, value: value, displayID: displayID)
        }
    }

    func read(vcp: VCP, displayID: CGDirectDisplayID) -> (current: UInt16, max: UInt16)? {
        if CGDisplayIsBuiltin(displayID) != 0 {
            return nil
        }
        return ddcQueue.sync {
            readOnQueue(command: vcp.rawValue, displayID: displayID)
        }
    }

    private func writeOnQueue(command: UInt8, value: UInt16, displayID: CGDirectDisplayID) -> Bool {
        #if arch(arm64)
        return writeArm64(command: command, value: value, displayID: displayID)
        #elseif arch(x86_64)
        return writeIntel(command: command, value: value, displayID: displayID)
        #else
        return false
        #endif
    }

    private func readOnQueue(command: UInt8, displayID: CGDirectDisplayID) -> (current: UInt16, max: UInt16)? {
        #if arch(arm64)
        return readArm64(command: command, displayID: displayID)
        #elseif arch(x86_64)
        return readIntel(command: command, displayID: displayID)
        #else
        return nil
        #endif
    }

    // =========================================================================
    // ⚠️ QUAN TRỌNG CỰC KỲ (CRITICAL ARCHITECTURE - DO NOT DELETE OR MODIFY):
    // Cơ chế DDC/CI phần cứng cho Apple Silicon (ARM64) giao tiếp trực tiếp qua
    // private IOKit IOAVService. KHÔNG ĐƯỢC PHÉP rút gọn, xoá bỏ, hay thay thế bằng
    // DisplayServices / software gamma / window shade.
    //
    // Lý do kỹ thuật:
    // 1. Dual-write Latching (2 lần ghi I2C cách nhau 10ms):
    //    Chip scaler của các màn hình ngoài (HKC, Dell, LG, ASUS, BenQ, Samsung...)
    //    bắt buộc phải nhận 2 gói tin I2C liên tiếp với khoảng trễ 10ms (usleep(10000)).
    //    Nếu chỉ gửi 1 lần, scaler sẽ DROP và màn hình hoàn toàn KHÔNG đổi độ sáng.
    // 2. Checksum VESA DDC/CI:
    //    Công thức: (chipAddress << 1) ^ dataAddress ^ 0x84 ^ 0x03 ^ command ^ 0x00 ^ val
    //    Với chip 0x37 và dataAddress 0x51: tương đương 0xB8 ^ command ^ val.
    // 3. Định danh DCPAVServiceProxy qua IORegistry:
    //    Màn hình ngoài gắn qua cổng Type-C/DisplayPort Alt Mode được định danh
    //    bởi entry DCPAVServiceProxy có thuộc tính Location == "External" và map với
    //    tag dispext (dispext0, dispext1...) trong IODisplayLocation.
    // =========================================================================

    #if arch(arm64)
    private func transportForDisplay(displayID: CGDirectDisplayID) -> DDCTransport? {
        if let cached = transportCache[displayID] {
            return cached
        }

        guard let dict = DynamicBridge.coreDisplayInfoDictionary(displayID),
              let ioLocation = dict["IODisplayLocation"] as? String else {
            return nil
        }

        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }

        var iter: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(root, "IOService", IOOptionBits(kIORegistryIterateRecursively), &iter) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iter) }

        let nameBuf = UnsafeMutablePointer<CChar>.allocate(capacity: 512)
        let pathBuf = UnsafeMutablePointer<CChar>.allocate(capacity: 512)
        defer {
            nameBuf.deallocate()
            pathBuf.deallocate()
        }

        let extTag = ioLocation.components(separatedBy: "/").last?.components(separatedBy: "@").first ?? "dispext"
        var fallbackTransport: DDCTransport?

        while case let s = IOIteratorNext(iter), s != 0 {
            defer { IOObjectRelease(s) }
            IORegistryEntryGetName(s, nameBuf)
            let sName = String(cString: nameBuf)
            if sName == "DCPAVServiceProxy" {
                if let loc = IORegistryEntryCreateCFProperty(s, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String, loc == "External" {
                    if let avService = DynamicBridge.createAVService(s) {
                        let isMCDP = isMCDP29XX(service: s)
                        let chipAddr: UInt32 = isMCDP ? 0xB7 : 0x37
                        let transport = DDCTransport(service: avService, chipAddress: chipAddr)

                        IORegistryEntryGetPath(s, "IOService", pathBuf)
                        let sPath = String(cString: pathBuf)
                        if sPath.contains(extTag) || sPath.contains(ioLocation) {
                            transportCache[displayID] = transport
                            return transport
                        }
                        if fallbackTransport == nil {
                            fallbackTransport = transport
                        }
                    }
                }
            }
        }

        if let fallback = fallbackTransport {
            transportCache[displayID] = fallback
            return fallback
        }
        return nil
    }

    private func isMCDP29XX(service: io_service_t) -> Bool {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(service, "IOService", &parent) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(parent) }
        if let prov = IORegistryEntryCreateCFProperty(parent, "EPICProviderClass" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
            return prov == "AppleDCPMCDP29XX"
        }
        return false
    }

    private func writeArm64(command: UInt8, value: UInt16, displayID: CGDirectDisplayID) -> Bool {
        guard let transport = transportForDisplay(displayID: displayID) else { return false }

        let val = UInt8(max(0, min(100, value)))
        let checksum = UInt8((UInt32(transport.chipAddress) << 1) ^ ddcDataAddress) ^ 0x84 ^ 0x03 ^ command ^ 0x00 ^ val
        var packet: [UInt8] = [
            0x84,
            0x03,
            command,
            0x00,
            val,
            checksum
        ]

        // ⚠️ BẮT BUỘC: Gửi 2 lần liên tiếp cách nhau 10ms. Thiếu bước này màn hình ngoài sẽ DROP lệnh.
        usleep(10000)
        let res1 = DynamicBridge.writeI2C(service: transport.service, chipAddress: transport.chipAddress, dataAddress: ddcDataAddress, buffer: &packet, length: UInt32(packet.count))
        usleep(10000)
        let res2 = DynamicBridge.writeI2C(service: transport.service, chipAddress: transport.chipAddress, dataAddress: ddcDataAddress, buffer: &packet, length: UInt32(packet.count))
        if res1 == 0 || res2 == 0 {
            return true
        }

        // 🔄 SELF-HEALING RECOVERY:
        // Nếu cả 2 lần gửi đều thất bại, con trỏ IOAVService có thể đã bị huỷ sau khi máy Mac ngủ (sleep/wake).
        // Lập tức loại bỏ cache cũ, quét lại IORegistry để lấy IOAVService mới và thử ghi lại 1 lần nữa!
        transportCache.removeValue(forKey: displayID)
        if let freshTransport = transportForDisplay(displayID: displayID) {
            let freshChecksum = UInt8((UInt32(freshTransport.chipAddress) << 1) ^ ddcDataAddress) ^ 0x84 ^ 0x03 ^ command ^ 0x00 ^ val
            packet[5] = freshChecksum
            usleep(10000)
            let retry1 = DynamicBridge.writeI2C(service: freshTransport.service, chipAddress: freshTransport.chipAddress, dataAddress: ddcDataAddress, buffer: &packet, length: UInt32(packet.count))
            usleep(10000)
            let retry2 = DynamicBridge.writeI2C(service: freshTransport.service, chipAddress: freshTransport.chipAddress, dataAddress: ddcDataAddress, buffer: &packet, length: UInt32(packet.count))
            if retry1 == 0 || retry2 == 0 {
                return true
            }
        }

        transportCache.removeValue(forKey: displayID)
        return false
    }

    private func readArm64(command: UInt8, displayID: CGDirectDisplayID) -> (UInt16, UInt16)? {
        guard let transport = transportForDisplay(displayID: displayID) else { return nil }

        let checksum = UInt8((UInt32(transport.chipAddress) << 1) ^ ddcDataAddress) ^ 0x82 ^ 0x01 ^ command
        var packet: [UInt8] = [
            0x82,
            0x01,
            command,
            checksum
        ]
        var reply = [UInt8](repeating: 0, count: 11)

        for _ in 1...3 {
            usleep(10000)
            if DynamicBridge.writeI2C(service: transport.service, chipAddress: transport.chipAddress, dataAddress: ddcDataAddress, buffer: &packet, length: UInt32(packet.count)) != 0 {
                continue
            }
            usleep(transport.chipAddress == 0xB7 ? 50000 : 40000)
            if DynamicBridge.readI2C(service: transport.service, chipAddress: transport.chipAddress, dataAddress: 0, buffer: &reply, length: UInt32(reply.count)) == 0 {
                var replyChk: UInt8 = 0x50
                for b in reply.dropLast() {
                    replyChk ^= b
                }
                if replyChk == reply.last {
                    let maxVal = UInt16(reply[6]) * 256 + UInt16(reply[7])
                    let curVal = UInt16(reply[8]) * 256 + UInt16(reply[9])
                    if maxVal > 0 {
                        return (curVal, maxVal)
                    }
                }
            }
            usleep(20000)
        }

        // Thất bại toàn bộ sau 3 lần thử -> xoá cache để tránh giữ con trỏ chết sau khi sleep
        transportCache.removeValue(forKey: displayID)
        return nil
    }
    #endif

    // MARK: - Intel (x86_64) DDC Implementation

    #if arch(x86_64)
    private func framebufferForDisplay(displayID: CGDirectDisplayID) -> io_service_t? {
        let service = DynamicBridge.serviceForDisplayNumber(displayID)
        if service != 0 {
            return service
        }

        var portIterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOFramebuffer"), &portIterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(portIterator) }

        while case let port = IOIteratorNext(portIterator), port != 0 {
            let dict = IODisplayCreateInfoDictionary(port, IOOptionBits(kIODisplayOnlyPreferredName)).takeRetainedValue() as NSDictionary
            let portVendor = (dict[kDisplayVendorID] as? CFIndex).flatMap { UInt32(bitPattern: Int32(exactly: $0) ?? 0) } ?? 0
            let portProduct = (dict[kDisplayProductID] as? CFIndex).flatMap { UInt32(bitPattern: Int32(exactly: $0) ?? 0) } ?? 0

            if portVendor == CGDisplayVendorNumber(displayID) && portProduct == CGDisplayModelNumber(displayID) {
                return port
            }
            IOObjectRelease(port)
        }
        return nil
    }

    private func writeIntel(command: UInt8, value: UInt16, displayID: CGDirectDisplayID) -> Bool {
        guard let fb = framebufferForDisplay(displayID: displayID) else { return false }
        defer { IOObjectRelease(fb) }

        var data = [UInt8](repeating: 0, count: 7)
        data[0] = 0x51
        data[1] = 0x84
        data[2] = 0x03
        data[3] = command
        data[4] = UInt8(value >> 8)
        data[5] = UInt8(value & 0xFF)
        data[6] = 0x6E ^ data[0] ^ data[1] ^ data[2] ^ data[3] ^ data[4] ^ data[5]

        var success = false
        for _ in 1...2 {
            usleep(10000)
            var request = IOI2CRequest()
            request.commFlags = 0
            request.sendAddress = 0x6E
            request.sendTransactionType = IOOptionBits(kIOI2CSimpleTransactionType)
            request.sendBuffer = withUnsafePointer(to: &data[0]) { vm_address_t(bitPattern: $0) }
            request.sendBytes = UInt32(data.count)
            request.replyTransactionType = IOOptionBits(kIOI2CNoTransactionType)
            request.replyBytes = 0

            var busCount: IOItemCount = 0
            if IOFBGetI2CInterfaceCount(fb, &busCount) == KERN_SUCCESS, busCount > 0 {
                for bus: IOOptionBits in 0..<busCount {
                    var interface: io_service_t = 0
                    if IOFBCopyI2CInterfaceForBus(fb, bus, &interface) == KERN_SUCCESS {
                        var connect: IOI2CConnectRef?
                        if IOI2CInterfaceOpen(interface, IOOptionBits(), &connect) == KERN_SUCCESS, let connect = connect {
                            if IOI2CSendRequest(connect, IOOptionBits(), &request) == KERN_SUCCESS, request.result == KERN_SUCCESS {
                                success = true
                            }
                            IOI2CInterfaceClose(connect, IOOptionBits())
                        }
                        IOObjectRelease(interface)
                    }
                    if success { break }
                }
            }
            if success { break }
        }
        return success
    }

    private func readIntel(command: UInt8, displayID: CGDirectDisplayID) -> (UInt16, UInt16)? {
        guard let fb = framebufferForDisplay(displayID: displayID) else { return nil }
        defer { IOObjectRelease(fb) }

        var data: [UInt8] = [0x51, 0x82, 0x01, command, 0]
        data[4] = 0x6E ^ data[0] ^ data[1] ^ data[2] ^ data[3]
        var reply = [UInt8](repeating: 0, count: 11)

        for _ in 1...3 {
            usleep(10000)
            var request = IOI2CRequest()
            request.commFlags = 0
            request.sendAddress = 0x6E
            request.sendTransactionType = IOOptionBits(kIOI2CSimpleTransactionType)
            request.sendBuffer = withUnsafePointer(to: &data[0]) { vm_address_t(bitPattern: $0) }
            request.sendBytes = UInt32(data.count)
            request.minReplyDelay = 10
            request.replyAddress = 0x6F
            request.replySubAddress = 0x51
            request.replyTransactionType = IOOptionBits(kIOI2CDDCciReplyTransactionType)
            request.replyBytes = UInt32(reply.count)
            request.replyBuffer = withUnsafePointer(to: &reply[0]) { vm_address_t(bitPattern: $0) }

            var busCount: IOItemCount = 0
            if IOFBGetI2CInterfaceCount(fb, &busCount) == KERN_SUCCESS, busCount > 0 {
                for bus: IOOptionBits in 0..<busCount {
                    var interface: io_service_t = 0
                    if IOFBCopyI2CInterfaceForBus(fb, bus, &interface) == KERN_SUCCESS {
                        var connect: IOI2CConnectRef?
                        if IOI2CInterfaceOpen(interface, IOOptionBits(), &connect) == KERN_SUCCESS, let connect = connect {
                            let sendRes = IOI2CSendRequest(connect, IOOptionBits(), &request)
                            IOI2CInterfaceClose(connect, IOOptionBits())
                            if sendRes == KERN_SUCCESS, request.result == KERN_SUCCESS {
                                let (mh, ml, sh, sl) = (reply[6], reply[7], reply[8], reply[9])
                                let maxVal = UInt16(mh << 8) + UInt16(ml)
                                let curVal = UInt16(sh << 8) + UInt16(sl)
                                IOObjectRelease(interface)
                                return (curVal, maxVal)
                            }
                        }
                        IOObjectRelease(interface)
                    }
                }
            }
            usleep(20000)
        }
        return nil
    }
    #endif
}
