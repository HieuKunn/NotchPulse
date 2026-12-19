import Foundation

/// The protocol that this service will vend as its API. This protocol will also need to be visible to the process hosting the service.
@objc protocol NotchPulseXPCHelperProtocol {
    func isAccessibilityAuthorized(with reply: @escaping (Bool) -> Void)
    func requestAccessibilityAuthorization()
    func ensureAccessibilityAuthorization(_ promptIfNeeded: Bool, with reply: @escaping (Bool) -> Void)
    // Keyboard backlight / CoreBrightness access (performed by the helper)
    func isKeyboardBrightnessAvailable(with reply: @escaping (Bool) -> Void)
    func currentKeyboardBrightness(with reply: @escaping (NSNumber?) -> Void)
    func setKeyboardBrightness(_ value: Float, with reply: @escaping (Bool) -> Void)
    // Screen brightness access (performed by the helper)
    func isScreenBrightnessAvailable(with reply: @escaping (Bool) -> Void)
    func currentScreenBrightness(with reply: @escaping (NSNumber?) -> Void)
    func setScreenBrightness(_ value: Float, with reply: @escaping (Bool) -> Void)
    // Multi-display screen brightness access (built-in Retina vs external)
    func isDisplayBrightnessAvailable(for displayID: UInt32, with reply: @escaping (Bool) -> Void)
    func currentDisplayBrightness(for displayID: UInt32, with reply: @escaping (NSNumber?) -> Void)
    func setDisplayBrightness(_ value: Float, for displayID: UInt32, with reply: @escaping (Bool) -> Void)
    // Multi-display DDC audio volume access
    func currentDisplayVolume(for displayID: UInt32, with reply: @escaping (NSNumber?) -> Void)
    func setDisplayVolume(_ value: Float, for displayID: UInt32, with reply: @escaping (Bool) -> Void)
    // Multi-display DDC hardware contrast access
    func currentDisplayContrast(for displayID: UInt32, with reply: @escaping (NSNumber?) -> Void)
    func setDisplayContrast(_ value: Float, for displayID: UInt32, with reply: @escaping (Bool) -> Void)
    // DDC cache invalidation & hardware probe
    func resetDDCCache(with reply: @escaping (Bool) -> Void)
    func isDDCSupported(for displayID: UInt32, with reply: @escaping (Bool) -> Void)
}

