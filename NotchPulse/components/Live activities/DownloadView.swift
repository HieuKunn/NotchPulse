import Foundation
import SwiftUI

enum Browser {
    case safari
    case chrome
}

struct DownloadFile {
    var name: String
    var size: Int
    var formattedSize: String
    var browser: Browser = .safari
    var browserBundleIdentifier: String? = nil
}

class DownloadWatcher: ObservableObject {
    @Published var downloadFiles: [DownloadFile] = []
}

struct DownloadArea: View {
    @EnvironmentObject var watcher: DownloadWatcher

    var body: some View {
        if let file = watcher.downloadFiles.first {
            let resolvedBundleID = file.browserBundleIdentifier ?? DynamicBrowserDiscovery.defaultBrowserBundleID()
            HStack(alignment: .center) {
                HStack {
                    if let bundleID = resolvedBundleID {
                        AppIcon(for: bundleID)
                    } else {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading) {
                        Text(loc("Download"))
                        Text(loc("In progress")).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                HStack(spacing: 12) {
                    VStack(alignment: .trailing) {
                        Text(file.formattedSize)
                        Text(file.name).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
