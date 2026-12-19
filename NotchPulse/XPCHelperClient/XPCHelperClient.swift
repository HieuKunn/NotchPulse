import Foundation
import Cocoa
import AsyncXPCConnection

final class XPCHelperClient: NSObject {
    nonisolated static let shared = XPCHelperClient()
    
    private let serviceName = "com.notchpulse.NotchPulseXPCHelper"
    
    private var remoteService: RemoteXPCService<NotchPulseXPCHelperProtocol>?
    private var connection: NSXPCConnection?
    private var lastKnownAuthorization: Bool?
    private var monitoringTask: Task<Void, Never>?
    @MainActor private var hasPromptedAccessibility = false
    
    deinit {
        connection?.invalidate()
        stopMonitoringAccessibilityAuthorization()
    }
    
    // MARK: - Connection Management (Main Actor Isolated)
    
    @MainActor
    private func ensureRemoteService() -> RemoteXPCService<NotchPulseXPCHelperProtocol> {
        if let existing = remoteService {
            return existing
        }
        
        let conn = NSXPCConnection(serviceName: serviceName)
        
        conn.interruptionHandler = { [weak self] in
            Task { @MainActor in
                self?.connection = nil
                self?.remoteService = nil
            }
        }
        
        conn.invalidationHandler = { [weak self] in
            Task { @MainActor in
                self?.connection = nil
                self?.remoteService = nil
            }
        }
        
        conn.resume()
        
        let service = RemoteXPCService<NotchPulseXPCHelperProtocol>(
            connection: conn,
            remoteInterface: NotchPulseXPCHelperProtocol.self
        )
        
        connection = conn
        remoteService = service
        return service
    }
    
    @MainActor
    private func getRemoteService() -> RemoteXPCService<NotchPulseXPCHelperProtocol>? {
        remoteService
    }
    
    @MainActor
    private func notifyAuthorizationChange(_ granted: Bool) {
        guard lastKnownAuthorization != granted else { return }
        lastKnownAuthorization = granted
        NotificationCenter.default.post(
            name: .accessibilityAuthorizationChanged,
            object: nil,
            userInfo: ["granted": granted]
        )
    }

    // MARK: - Monitoring
    nonisolated func startMonitoringAccessibilityAuthorization(every interval: TimeInterval = 3.0) {
        // Ensure only one monitor exists
        stopMonitoringAccessibilityAuthorization()
        monitoringTask = Task.detached { [weak self] in
            guard let self = self else { return }
            while !Task.isCancelled {
                // Keep monitoring so revoked or invalidated TCC grants are detected and recovered automatically
                let authorized = await self.isAccessibilityAuthorized()
                let sleepDuration = authorized ? max(interval, 8.0) : interval
                do {
                    try await Task.sleep(for: .seconds(sleepDuration))
                } catch { break }
            }
        }
    }

    nonisolated func stopMonitoringAccessibilityAuthorization() {
        monitoringTask?.cancel()
        monitoringTask = nil
    }

    // Expose whether the client is actively monitoring (useful for tests/debug)
    var isMonitoring: Bool {
        return monitoringTask != nil
    }
    
    // MARK: - Accessibility
    
    nonisolated func requestAccessibilityAuthorization() {
        let perform: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            if AXIsProcessTrusted() {
                self.hasPromptedAccessibility = false
                self.notifyAuthorizationChange(true)
                return
            }

            // Prompt once cleanly via macOS native dialog; on repeat clicks (when macOS suppresses repeat modals), open System Settings directly
            if !self.hasPromptedAccessibility {
                self.hasPromptedAccessibility = true
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                let isTrusted = AXIsProcessTrustedWithOptions(options)
                self.notifyAuthorizationChange(isTrusted)
            } else {
                PermissionsManager.shared.openSystemSettings(for: .accessibility)
            }
        }

        if Thread.isMainThread {
            MainActor.assumeIsolated {
                perform()
            }
        } else {
            DispatchQueue.main.async {
                perform()
            }
        }
    }
    
    nonisolated func isAccessibilityAuthorized() async -> Bool {
        // Authoritative check for the main process that owns the HID/AX event taps.
        let authorized = AXIsProcessTrusted()
        await MainActor.run {
            notifyAuthorizationChange(authorized)
        }
        return authorized
    }
    
    nonisolated func ensureAccessibilityAuthorization(promptIfNeeded: Bool) async -> Bool {
        if AXIsProcessTrusted() {
            await MainActor.run {
                notifyAuthorizationChange(true)
            }
            return true
        }
        
        if promptIfNeeded {
            await MainActor.run {
                requestAccessibilityAuthorization()
            }
        }
        
        try? await Task.sleep(for: .milliseconds(500))
        let directCheck = AXIsProcessTrusted()
        await MainActor.run {
            notifyAuthorizationChange(directCheck)
        }
        return directCheck
    }
    
    // MARK: - Keyboard Brightness
    
    nonisolated func isKeyboardBrightnessAvailable() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.isKeyboardBrightnessAvailable { available in
                    continuation.resume(returning: available)
                }
            }
        } catch {
            return false
        }
    }
    
    nonisolated func currentKeyboardBrightness() async -> Float? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: NSNumber? = try await service.withContinuation { service, continuation in
                service.currentKeyboardBrightness { value in
                    continuation.resume(returning: value)
                }
            }
            return result?.floatValue
        } catch {
            return nil
        }
    }
    
    nonisolated func setKeyboardBrightness(_ value: Float) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.setKeyboardBrightness(value) { success in
                    continuation.resume(returning: success)
                }
            }
        } catch {
            return false
        }
    }
    
    // MARK: - Screen Brightness
    
    nonisolated func isScreenBrightnessAvailable() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.isScreenBrightnessAvailable { available in
                    continuation.resume(returning: available)
                }
            }
        } catch {
            return false
        }
    }
    
    nonisolated func currentScreenBrightness() async -> Float? {
        await currentDisplayBrightness(for: CGMainDisplayID())
    }
    
    nonisolated func setScreenBrightness(_ value: Float) async -> Bool {
        await setDisplayBrightness(value, for: CGMainDisplayID())
    }

    nonisolated func currentDisplayBrightness(for displayID: UInt32) async -> Float? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: NSNumber? = try await service.withContinuation { service, continuation in
                service.currentDisplayBrightness(for: displayID) { value in
                    continuation.resume(returning: value)
                }
            }
            return result?.floatValue
        } catch {
            return nil
        }
    }

    nonisolated func setDisplayBrightness(_ value: Float, for displayID: UInt32) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.setDisplayBrightness(value, for: displayID) { success in
                    continuation.resume(returning: success)
                }
            }
        } catch {
            return false
        }
    }

    // MARK: - External Display Volume (DDC)

    nonisolated func currentDisplayVolume(for displayID: UInt32) async -> Float? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: NSNumber? = try await service.withContinuation { service, continuation in
                service.currentDisplayVolume(for: displayID) { value in
                    continuation.resume(returning: value)
                }
            }
            return result?.floatValue
        } catch {
            return nil
        }
    }

    nonisolated func setDisplayVolume(_ value: Float, for displayID: UInt32) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.setDisplayVolume(value, for: displayID) { success in
                    continuation.resume(returning: success)
                }
            }
        } catch {
            return false
        }
    }

    // MARK: - External Display Contrast (DDC)

    nonisolated func currentDisplayContrast(for displayID: UInt32) async -> Float? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: NSNumber? = try await service.withContinuation { service, continuation in
                service.currentDisplayContrast(for: displayID) { value in
                    continuation.resume(returning: value)
                }
            }
            return result?.floatValue
        } catch {
            return nil
        }
    }

    nonisolated func setDisplayContrast(_ value: Float, for displayID: UInt32) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.setDisplayContrast(value, for: displayID) { success in
                    continuation.resume(returning: success)
                }
            }
        } catch {
            return false
        }
    }

    // MARK: - DDC Cache Invalidation & Hardware Probe

    nonisolated func resetDDCCache() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.resetDDCCache { success in
                    continuation.resume(returning: success)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func isDDCSupported(for displayID: UInt32) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.isDDCSupported(for: displayID) { supported in
                    continuation.resume(returning: supported)
                }
            }
        } catch {
            return false
        }
    }
}

extension Notification.Name {
    static let accessibilityAuthorizationChanged = Notification.Name("accessibilityAuthorizationChanged")
}


