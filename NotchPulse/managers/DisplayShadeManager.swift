//
//  DisplayShadeManager.swift
//  NotchPulse
//
//  No-op screen shade manager: NotchPulse never draws artificial dark window covers over displays.
//

import CoreGraphics
import Foundation

@MainActor
final class DisplayShadeManager {
    static let shared = DisplayShadeManager()

    private init() {}

    func setBrightness(_ value: Float, for displayID: CGDirectDisplayID) {}
    func removeShade(for displayID: CGDirectDisplayID) {}
    func removeAllShades() {}
}
