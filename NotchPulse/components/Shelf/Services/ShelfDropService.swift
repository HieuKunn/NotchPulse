import AppKit
import Foundation
import UniformTypeIdentifiers

struct ShelfDropService {
    /// Synchronously snapshots all dragged file URLs from `NSPasteboard(name: .drag)`.
    /// Must be called inside `onDrop` before returning, because macOS may invalidate
    /// `NSItemProvider` references for large multi-file Finder batches once the drag session ends.
    static func snapshotDraggedFileURLs() -> [URL] {
        let dragPasteboard = NSPasteboard(name: .drag)
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        guard let rawURLs = dragPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL],
              !rawURLs.isEmpty else {
            return []
        }

        var seenPaths = Set<String>()
        var resolved: [URL] = []
        for url in rawURLs {
            let pathURL = (url as NSURL).filePathURL ?? url.standardizedFileURL
            guard pathURL.isFileURL, FileManager.default.fileExists(atPath: pathURL.path) else { continue }
            if seenPaths.insert(pathURL.path).inserted {
                resolved.append(pathURL)
            }
        }
        return resolved
    }

    /// Creates `ShelfItem` entries concurrently off the main thread for a batch of file URLs.
    static func items(fromFileURLs urls: [URL]) async -> [ShelfItem] {
        guard !urls.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            var indexed: [(Int, ShelfItem)] = []
            indexed.reserveCapacity(urls.count)
            await withTaskGroup(of: (Int, ShelfItem?).self) { group in
                for (index, url) in urls.enumerated() {
                    group.addTask {
                        guard let bookmark = createBookmark(for: url) else {
                            return (index, nil)
                        }
                        let item = await ShelfItem(kind: .file(bookmark: bookmark), isTemporary: false)
                        return (index, item)
                    }
                }
                for await (index, item) in group {
                    if let item {
                        indexed.append((index, item))
                    }
                }
            }
            indexed.sort { $0.0 < $1.0 }
            return indexed.map(\.1)
        }.value
    }

    static func items(from providers: [NSItemProvider]) async -> [ShelfItem] {
        guard !providers.isEmpty else { return [] }
        var indexed: [(Int, ShelfItem)] = []
        indexed.reserveCapacity(providers.count)
        await withTaskGroup(of: (Int, ShelfItem?).self) { group in
            for (index, provider) in providers.enumerated() {
                group.addTask {
                    let item = await processProvider(provider)
                    return (index, item)
                }
            }
            for await (index, item) in group {
                if let item {
                    indexed.append((index, item))
                }
            }
        }
        indexed.sort { $0.0 < $1.0 }
        return indexed.map(\.1)
    }

    private static func processProvider(_ provider: NSItemProvider) async -> ShelfItem? {
        if let actualFileURL = await provider.extractFileURL() {
            if let bookmark = createBookmark(for: actualFileURL) {
                return await ShelfItem(kind: .file(bookmark: bookmark), isTemporary: false)
            }
            return nil
        }

        if let url = await provider.extractURL() {
            if url.isFileURL {
                if let bookmark = createBookmark(for: url) {
                    return await ShelfItem(kind: .file(bookmark: bookmark), isTemporary: false)
                }
            } else {
                return await ShelfItem(kind: .link(url: url), isTemporary: false)
            }
            return nil
        }

        if let text = await provider.extractText() {
            return await ShelfItem(kind: .text(string: text), isTemporary: false)
        }

        if let data = await provider.loadData() {
            if let tempDataURL = await TemporaryFileStorageService.shared.createTempFile(for: .data(data, suggestedName: provider.suggestedName)),
               let bookmark = createBookmark(for: tempDataURL) {
                return await ShelfItem(kind: .file(bookmark: bookmark), isTemporary: true)
            }
            return nil
        }

        if let fileURL = await provider.extractItem() {
            if let bookmark = createBookmark(for: fileURL) {
                return await ShelfItem(kind: .file(bookmark: bookmark), isTemporary: false)
            }
        }

        return nil
    }

    private static func createBookmark(for url: URL) -> Data? {
        return (try? Bookmark(url: url))?.data
    }
}
