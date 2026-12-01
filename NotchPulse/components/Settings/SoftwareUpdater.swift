import AppKit
import Defaults
import Sparkle
import SwiftUI

final class CheckForUpdatesViewModel: ObservableObject {
    @Published var canCheckForUpdates: Bool

    init(updater: SPUUpdater) {
        self.canCheckForUpdates = updater.canCheckForUpdates
        updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .assign(to: &$canCheckForUpdates)
    }
}

struct CheckForUpdatesView: View {
    @Default(.appLanguage) var appLanguage: AppLanguage
    @StateObject private var checkForUpdatesViewModel: CheckForUpdatesViewModel
    @ObservedObject private var updateDelegate = AppUpdaterDelegate.shared
    private let updater: SPUUpdater

    init(updater: SPUUpdater) {
        self.updater = updater
        _checkForUpdatesViewModel = StateObject(wrappedValue: CheckForUpdatesViewModel(updater: updater))
    }

    private var isButtonEnabled: Bool {
        checkForUpdatesViewModel.canCheckForUpdates || updateDelegate.isUpdateAvailable
    }

    var body: some View {
        Button(loc("Check for Updates…")) {
            triggerUpdateCheck()
        }
        .disabled(!isButtonEnabled)
    }

    private func triggerUpdateCheck() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        if checkForUpdatesViewModel.canCheckForUpdates {
            updater.checkForUpdates()
        } else {
            // A background update session / window is already active — surface it directly
            var surfacedExistingWindow = false
            for window in NSApp.windows where window.className.contains("SU") || window.title.contains("Update") {
                window.makeKeyAndOrderFront(nil)
                window.orderFrontRegardless()
                surfacedExistingWindow = true
            }
            if !surfacedExistingWindow {
                updater.checkForUpdates()
            }
        }
    }
}

struct UpdaterSettingsView: View {
    private let updater: SPUUpdater

    @State private var automaticallyChecksForUpdates: Bool
    @State private var automaticallyDownloadsUpdates: Bool

    init(updater: SPUUpdater) {
        self.updater = updater
        self.automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        self.automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
    }

    @ObservedObject private var updateDelegate = AppUpdaterDelegate.shared

    var body: some View {
        Section {
            Toggle(loc("Automatically check for updates"), isOn: $automaticallyChecksForUpdates)
                .onChange(of: automaticallyChecksForUpdates) { _, newValue in
                    updater.automaticallyChecksForUpdates = newValue
                }

            Toggle(loc("Automatically download updates"), isOn: $automaticallyDownloadsUpdates)
                .disabled(!automaticallyChecksForUpdates)
                .onChange(of: automaticallyDownloadsUpdates) { _, newValue in
                    updater.automaticallyDownloadsUpdates = newValue
                }

            Divider()

            VStack(alignment: .trailing, spacing: 6) {
                HStack {
                    Spacer()
                    CheckForUpdatesView(updater: updater)
                }

                if updateDelegate.isUpdateAvailable {
                    Text(loc("NotchPulse v%@ (Latest Release)", updateDelegate.latestVersionString))
                        .font(.caption)
                        .foregroundColor(.green)
                }
            }
        } header: {
            HStack {
                Text(loc("Software updates"))
            }
        }
    }
}
