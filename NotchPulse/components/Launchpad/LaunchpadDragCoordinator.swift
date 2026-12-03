import AppKit
import Combine
import Foundation
import SwiftUI

/// Isolated observable pointer position so 120Hz drag motion only invalidates the single floating drag preview.
@MainActor
final class LaunchpadDragCursor: ObservableObject {
    @Published var location: CGPoint = .zero
}

/// Coordinates smooth, 120Hz pointer drag-and-drop across Launchpad pages,
/// edge page-flipping, folder creation/addition, and extracting apps from folders.
@MainActor
final class LaunchpadDragCoordinator: ObservableObject {
    let cursor = LaunchpadDragCursor()

    @Published private(set) var activeNode: LaunchpadNode? = nil
    @Published private(set) var sourceFolderId: UUID? = nil
    @Published private(set) var mergeTargetNodeId: String? = nil
    @Published private(set) var reorderTargetIndex: Int? = nil
    @Published private(set) var edgeTurnDirection: Int? = nil
    @Published private(set) var isFolderHiddenForExtraction: Bool = false
    @Published private(set) var springLoadedFolderId: UUID? = nil
    @Published private(set) var folderEdgeTurnDirection: Int? = nil

    private var tileFrames: [String: CGRect] = [:]
    private var orderedTileIds: [String] = []
    private var tileIndexOffset: Int = 0
    private var activeFolderItemsPerPage: Int? = nil
    private var folderCardRect: CGRect = .zero
    private var canvasSize: CGSize = .zero

    private var folderHoverTask: Task<Void, Never>?
    private var springOpenTask: Task<Void, Never>?
    private var pendingMergeCandidateId: String? = nil
    private var edgeTurnTask: Task<Void, Never>?
    private var folderEdgeTurnTask: Task<Void, Never>?
    private var folderExitTask: Task<Void, Never>?

    private var springLoadedOriginTileRect: CGRect = .zero
    private var hasEnteredSpringLoadedFolderCard: Bool = false
    private var isSpringLoadedCardRectReady: Bool = false
    private var springOpenedAt: Date = .distantPast
    private var minDistanceToSpringFolderCard: CGFloat = .greatestFiniteMagnitude

    var isDragging: Bool {
        activeNode != nil
    }

    func updateCanvasSize(_ size: CGSize) {
        canvasSize = size
    }

    func updateFolderCardFrame(_ rect: CGRect) {
        folderCardRect = rect
        if springLoadedFolderId != nil && !rect.isEmpty {
            isSpringLoadedCardRectReady = true
            if rect.contains(cursor.location) {
                hasEnteredSpringLoadedFolderCard = true
                minDistanceToSpringFolderCard = 0
            } else {
                minDistanceToSpringFolderCard = min(
                    minDistanceToSpringFolderCard,
                    Self.distance(from: cursor.location, to: rect)
                )
            }
        }
    }

    func updateTileFrames(
        orderedIds: [String],
        frames: [String: CGRect],
        baseIndexOffset: Int = 0,
        folderItemsPerPage: Int? = nil
    ) {
        orderedTileIds = orderedIds
        tileFrames = frames
        tileIndexOffset = baseIndexOffset
        activeFolderItemsPerPage = folderItemsPerPage
    }

    func beginDrag(node: LaunchpadNode, fromFolderId: UUID? = nil, at location: CGPoint) {
        guard activeNode == nil else { return }
        cursor.location = location
        activeNode = node
        sourceFolderId = fromFolderId
        mergeTargetNodeId = nil
        reorderTargetIndex = nil
        edgeTurnDirection = nil
        springLoadedFolderId = nil
        folderEdgeTurnDirection = nil
    }

    func cancelDrag(manager: LaunchpadManager) {
        if springLoadedFolderId != nil && sourceFolderId == nil {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) {
                manager.activeFolderId = nil
            }
        }
        resetState()
    }

    func updateDrag(at location: CGPoint, manager: LaunchpadManager) {
        guard let activeNode else { return }
        cursor.location = location

        // Active spring-loaded folder mode (main grid -> folder, or extracted from Folder A -> Folder B)
        if let springFolderId = springLoadedFolderId {
            if isSpringLoadedCardRectReady && !folderCardRect.isEmpty {
                if folderCardRect.contains(location) {
                    hasEnteredSpringLoadedFolderCard = true
                    minDistanceToSpringFolderCard = 0
                    folderExitTask?.cancel()
                    folderExitTask = nil

                    let isIncomingExternal = (sourceFolderId != springFolderId)
                    updateFolderEdgeTurn(
                        at: location,
                        folderId: springFolderId,
                        extraIncomingItem: isIncomingExternal,
                        manager: manager
                    )

                    let newIndex = computeNearestInsertIndex(
                        at: location,
                        excluding: activeNode.id,
                        maxPerPage: activeFolderItemsPerPage
                    )
                    if reorderTargetIndex != newIndex {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                            reorderTargetIndex = newIndex
                        }
                    }
                } else {
                    cancelFolderEdgeTimer()
                    let graceElapsed = Date().timeIntervalSince(springOpenedAt) >= 0.25
                    if graceElapsed {
                        if hasEnteredSpringLoadedFolderCard {
                            let exitRect = folderCardRect.insetBy(dx: -8, dy: -8)
                            let immediateExitRect = folderCardRect.insetBy(dx: -36, dy: -36)
                            if !immediateExitRect.contains(location) {
                                closeSpringLoadedFolder(manager: manager)
                            } else if !exitRect.contains(location) {
                                if folderExitTask == nil {
                                    folderExitTask = Task { @MainActor [weak self] in
                                        try? await Task.sleep(for: .milliseconds(110))
                                        guard let self, !Task.isCancelled, self.activeNode != nil, self.springLoadedFolderId == springFolderId else { return }
                                        self.closeSpringLoadedFolder(manager: manager)
                                    }
                                }
                            } else {
                                folderExitTask?.cancel()
                                folderExitTask = nil
                            }
                        } else {
                            let dist = Self.distance(from: location, to: folderCardRect)
                            minDistanceToSpringFolderCard = min(minDistanceToSpringFolderCard, dist)
                            let originZone = springLoadedOriginTileRect.insetBy(dx: -16, dy: -16)
                            if !originZone.contains(location) && dist > minDistanceToSpringFolderCard + 120 {
                                closeSpringLoadedFolder(manager: manager)
                            }
                        }
                    }
                }
            }
            return
        }

        // If dragging an app inside an open folder, detect dragging outside the folder card to close the folder and keep dragging on the grid
        if let sourceFolderId, manager.activeFolderId == sourceFolderId, !isFolderHiddenForExtraction {
            let exitRect = folderCardRect.insetBy(dx: -8, dy: -8)
            let immediateExitRect = folderCardRect.insetBy(dx: -36, dy: -36)
            if !folderCardRect.isEmpty && !immediateExitRect.contains(location) {
                cancelFolderEdgeTimer()
                folderExitTask?.cancel()
                folderExitTask = nil
                withAnimation(.spring(response: 0.22, dampingFraction: 0.88)) {
                    self.isFolderHiddenForExtraction = true
                }
            } else if !folderCardRect.isEmpty && !exitRect.contains(location) {
                cancelFolderEdgeTimer()
                if folderExitTask == nil {
                    folderExitTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(95))
                        guard let self, !Task.isCancelled, self.activeNode != nil else { return }
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.88)) {
                            self.isFolderHiddenForExtraction = true
                        }
                    }
                }
                cancelMergeAndEdgeTimers()
                return
            } else {
                folderExitTask?.cancel()
                folderExitTask = nil
                if !folderCardRect.isEmpty && folderCardRect.contains(location) {
                    updateFolderEdgeTurn(
                        at: location,
                        folderId: sourceFolderId,
                        extraIncomingItem: false,
                        manager: manager
                    )
                } else {
                    cancelFolderEdgeTimer()
                }
            }
        }

        let isOverlayFolderActive = manager.activeFolderId != nil && !isFolderHiddenForExtraction

        // Hit-test target tiles FIRST so trying to merge near left/right edge columns never flips pages
        var foundCenterTarget: String? = nil
        if !isOverlayFolderActive && !activeNode.isFolder {
            for id in orderedTileIds where id != activeNode.id {
                guard let rect = tileFrames[id] else { continue }
                let centerZone = rect.insetBy(dx: rect.width * 0.22, dy: rect.height * 0.22)
                if centerZone.contains(location) {
                    foundCenterTarget = id
                    break
                }
            }
        }

        let isNearAnyTile = !isOverlayFolderActive && tileFrames.values.contains {
            $0.insetBy(dx: -18, dy: -18).contains(location)
        }

        // Check left/right edge auto-page flip only when strictly flush against outer screen bezel and away from any tile
        if foundCenterTarget == nil && !isNearAnyTile && mergeTargetNodeId == nil && !isOverlayFolderActive && manager.searchQuery.isEmpty && canvasSize.width > 0 {
            let edgeMargin: CGFloat = 8
            let desiredDirection: Int?
            if location.x <= edgeMargin && manager.currentPageIndex > 0 {
                desiredDirection = -1
            } else if location.x >= canvasSize.width - edgeMargin {
                // Allow creating 1 extra page when dragging past last page (unless current page only had this dragged node)
                let currentCount = manager.pages[safe: manager.currentPageIndex]?.nodes.count ?? 0
                if manager.currentPageIndex < manager.pages.count - 1 || currentCount > 1 {
                    desiredDirection = 1
                } else {
                    desiredDirection = nil
                }
            } else {
                desiredDirection = nil
            }

            if desiredDirection != edgeTurnDirection {
                edgeTurnDirection = desiredDirection
                edgeTurnTask?.cancel()
                edgeTurnTask = nil
                if let dir = desiredDirection {
                    edgeTurnTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(850))
                        guard let self, !Task.isCancelled, self.activeNode != nil, self.mergeTargetNodeId == nil else { return }
                        let targetPage = manager.currentPageIndex + dir
                        if targetPage >= manager.pages.count {
                            _ = manager.ensurePage(at: targetPage)
                        }
                        if targetPage >= 0 && targetPage < manager.pages.count {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                                manager.currentPageIndex = targetPage
                            }
                            self.mergeTargetNodeId = nil
                            self.reorderTargetIndex = nil
                        }
                        self.edgeTurnDirection = nil
                    }
                }
            }
        } else {
            cancelEdgeTimer()
        }

        if let candidate = foundCenterTarget {
            if pendingMergeCandidateId != candidate {
                pendingMergeCandidateId = candidate
                mergeTargetNodeId = nil
                folderHoverTask?.cancel()
                springOpenTask?.cancel()
                springOpenTask = nil

                folderHoverTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(180))
                    guard let self, !Task.isCancelled, self.pendingMergeCandidateId == candidate else { return }
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                        self.mergeTargetNodeId = candidate
                        self.reorderTargetIndex = nil
                    }
                }

                if candidate.hasPrefix("folder:"),
                   let targetFolderUUID = UUID(uuidString: String(candidate.dropFirst("folder:".count))) {
                    let originRect = tileFrames[candidate] ?? .zero
                    springOpenTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(520))
                        guard let self,
                              !Task.isCancelled,
                              self.activeNode != nil,
                              self.pendingMergeCandidateId == candidate else { return }
                        self.openSpringLoadedFolder(
                            folderId: targetFolderUUID,
                            originTileRect: originRect,
                            manager: manager
                        )
                    }
                }
            }
            if mergeTargetNodeId == nil {
                let newIndex = computeNearestInsertIndex(
                    at: location,
                    excluding: activeNode.id,
                    maxPerPage: isOverlayFolderActive ? activeFolderItemsPerPage : nil
                )
                if reorderTargetIndex != newIndex {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                        reorderTargetIndex = newIndex
                    }
                }
            }
        } else {
            pendingMergeCandidateId = nil
            folderHoverTask?.cancel()
            folderHoverTask = nil
            springOpenTask?.cancel()
            springOpenTask = nil
            if mergeTargetNodeId != nil {
                withAnimation(.easeOut(duration: 0.15)) {
                    mergeTargetNodeId = nil
                }
            }
            let newIndex = computeNearestInsertIndex(
                at: location,
                excluding: activeNode.id,
                maxPerPage: isOverlayFolderActive ? activeFolderItemsPerPage : nil
            )
            if reorderTargetIndex != newIndex {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                    reorderTargetIndex = newIndex
                }
            }
        }
    }

    func endDrag(manager: LaunchpadManager) {
        guard let draggedNode = activeNode else {
            resetState()
            return
        }

        let resolvedSpringFolderId = springLoadedFolderId
        let resolvedMergeId = mergeTargetNodeId
        let resolvedReorderIdx = reorderTargetIndex
        cancelEdgeTimer()

        // Case 0: Dropping while a spring-loaded folder is open -> insert into the hovered slot and keep folder open
        if let targetFolderId = resolvedSpringFolderId, let app = draggedNode.asApp {
            if let originFolderId = sourceFolderId {
                if originFolderId == targetFolderId {
                    let targetIdx = resolvedReorderIdx ?? manager.folder(withId: originFolderId)?.items.count ?? 0
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                        manager.reorderApp(app.id, insideFolder: originFolderId, toIndex: targetIdx)
                    }
                    resetState()
                } else {
                    var tx = Transaction(animation: nil)
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        manager.moveApp(app.id, fromFolder: originFolderId, intoFolder: targetFolderId, at: resolvedReorderIdx)
                        resetState()
                    }
                }
            } else {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                    manager.insertApp(app.id, intoFolder: targetFolderId, at: resolvedReorderIdx)
                }
                resetState()
            }
            return
        }

        defer { resetState() }

        let currentPage = max(0, min(manager.currentPageIndex, max(0, manager.pages.count - 1)))

        // Case 1: Dragging an app that started inside a folder
        if let originFolderId = sourceFolderId {
            if !isFolderHiddenForExtraction, manager.activeFolderId == originFolderId, let app = draggedNode.asApp {
                if let targetIdx = resolvedReorderIdx {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                        manager.reorderApp(app.id, insideFolder: originFolderId, toIndex: targetIdx)
                    }
                }
            } else if let app = draggedNode.asApp {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                    if let mergeId = resolvedMergeId, !mergeId.hasPrefix("folder:") {
                        manager.moveAppOutOfFolder(appId: app.id, fromFolder: originFolderId, toPage: currentPage, index: nil)
                        manager.dropNode(draggedNode.id, onto: mergeId)
                    } else if let mergeId = resolvedMergeId, mergeId.hasPrefix("folder:"),
                              let targetFolderUUID = UUID(uuidString: String(mergeId.dropFirst("folder:".count))) {
                        if targetFolderUUID != originFolderId {
                            manager.moveAppOutOfFolder(appId: app.id, fromFolder: originFolderId, toPage: currentPage, index: nil)
                            manager.addApp(app.id, toFolder: targetFolderUUID)
                        }
                    } else {
                        manager.moveAppOutOfFolder(appId: app.id, fromFolder: originFolderId, toPage: currentPage, index: resolvedReorderIdx)
                    }
                    manager.activeFolderId = nil
                }
            }
            return
        }

        // Case 2: Main grid drop onto another node -> merge into folder / add to folder
        if let mergeId = resolvedMergeId {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                manager.dropNode(draggedNode.id, onto: mergeId)
            }
            return
        }

        // Case 3: Reorder or cross-page move
        if let insertIdx = resolvedReorderIdx {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                manager.moveNode(nodeId: draggedNode.id, toPage: currentPage, index: insertIdx)
            }
        } else if let existingPageIdx = manager.pages.firstIndex(where: { $0.nodes.contains(where: { $0.id == draggedNode.id }) }),
                  existingPageIdx != currentPage {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                manager.moveNode(nodeId: draggedNode.id, toPage: currentPage, index: nil)
            }
        } else {
            manager.pruneEmptyPages()
        }
    }

    private func openSpringLoadedFolder(folderId: UUID, originTileRect: CGRect, manager: LaunchpadManager) {
        cancelMergeAndEdgeTimers()
        folderExitTask?.cancel()
        folderExitTask = nil

        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)

        springLoadedOriginTileRect = originTileRect
        hasEnteredSpringLoadedFolderCard = false
        isSpringLoadedCardRectReady = false
        springOpenedAt = Date()
        minDistanceToSpringFolderCard = .greatestFiniteMagnitude

        let initialCount = manager.folder(withId: folderId)?.items.count ?? 0
        let adjustedCount = (sourceFolderId == folderId) ? max(0, initialCount - 1) : initialCount
        reorderTargetIndex = adjustedCount
        manager.activeFolderPageIndex = 0

        withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
            springLoadedFolderId = folderId
            if sourceFolderId == nil {
                manager.activeFolderId = folderId
            }
        }
    }

    private func closeSpringLoadedFolder(manager: LaunchpadManager) {
        folderExitTask?.cancel()
        folderExitTask = nil
        cancelFolderEdgeTimer()

        withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) {
            springLoadedFolderId = nil
            reorderTargetIndex = nil
            hasEnteredSpringLoadedFolderCard = false
            isSpringLoadedCardRectReady = false
            minDistanceToSpringFolderCard = .greatestFiniteMagnitude
            if sourceFolderId == nil {
                manager.activeFolderId = nil
            } else {
                isFolderHiddenForExtraction = true
            }
        }
    }

    private func updateFolderEdgeTurn(
        at location: CGPoint,
        folderId: UUID,
        extraIncomingItem: Bool,
        manager: LaunchpadManager
    ) {
        guard !folderCardRect.isEmpty, folderCardRect.contains(location) else {
            cancelFolderEdgeTimer()
            return
        }

        let pageCount = manager.folderPageCount(for: folderId, extraItems: extraIncomingItem ? 1 : 0)
        guard pageCount > 1 else {
            cancelFolderEdgeTimer()
            return
        }

        let edgeBand: CGFloat = 34
        let desiredDirection: Int?
        if location.x <= folderCardRect.minX + edgeBand && manager.activeFolderPageIndex > 0 {
            desiredDirection = -1
        } else if location.x >= folderCardRect.maxX - edgeBand && manager.activeFolderPageIndex < pageCount - 1 {
            desiredDirection = 1
        } else {
            desiredDirection = nil
        }

        if desiredDirection != folderEdgeTurnDirection {
            folderEdgeTurnDirection = desiredDirection
            folderEdgeTurnTask?.cancel()
            folderEdgeTurnTask = nil
            if let dir = desiredDirection {
                folderEdgeTurnTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(600))
                    guard let self, !Task.isCancelled, self.activeNode != nil else { return }
                    let currentCount = manager.folderPageCount(for: folderId, extraItems: extraIncomingItem ? 1 : 0)
                    let targetPage = max(0, min(manager.activeFolderPageIndex + dir, max(0, currentCount - 1)))
                    if targetPage != manager.activeFolderPageIndex {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
                            manager.activeFolderPageIndex = targetPage
                        }
                    }
                    self.folderEdgeTurnDirection = nil
                }
            }
        }
    }

    private func computeNearestInsertIndex(
        at point: CGPoint,
        excluding excludedId: String,
        maxPerPage: Int? = nil
    ) -> Int? {
        guard !orderedTileIds.isEmpty else { return tileIndexOffset }

        // Filter out the excluded id so candidate slots map directly to positions in the remaining list
        let validIds = orderedTileIds.filter { $0 != excludedId }
        guard !validIds.isEmpty else { return tileIndexOffset }

        var bestIdx: Int?
        var bestDist: CGFloat = .greatestFiniteMagnitude

        for (index, id) in validIds.enumerated() {
            guard let rect = tileFrames[id] else { continue }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let dist = hypot(point.x - center.x, point.y - center.y)
            if dist < bestDist {
                bestDist = dist
                bestIdx = point.x > center.x ? index + 1 : index
            }
        }

        var localIdx: Int?
        // Allow dropping into trailing space after the last tile on the page without hijacking last-row labels
        if let lastId = validIds.last,
           let lastRect = tileFrames[lastId],
           point.y > lastRect.maxY + 8 || (point.x > lastRect.maxX + 4 && point.y > lastRect.minY) {
            localIdx = validIds.count
        } else {
            localIdx = bestIdx.map { max(0, min($0, validIds.count)) }
        }

        if let maxPerPage, validIds.count >= maxPerPage, let rawLocal = localIdx {
            localIdx = max(0, min(rawLocal, maxPerPage - 1))
        }

        return localIdx.map { tileIndexOffset + $0 }
    }

    private static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(0, max(rect.minX - point.x, point.x - rect.maxX))
        let dy = max(0, max(rect.minY - point.y, point.y - rect.maxY))
        return hypot(dx, dy)
    }

    private func cancelEdgeTimer() {
        edgeTurnDirection = nil
        edgeTurnTask?.cancel()
        edgeTurnTask = nil
    }

    private func cancelFolderEdgeTimer() {
        folderEdgeTurnDirection = nil
        folderEdgeTurnTask?.cancel()
        folderEdgeTurnTask = nil
    }

    private func cancelMergeAndEdgeTimers() {
        pendingMergeCandidateId = nil
        folderHoverTask?.cancel()
        folderHoverTask = nil
        springOpenTask?.cancel()
        springOpenTask = nil
        mergeTargetNodeId = nil
        cancelEdgeTimer()
    }

    private func resetState() {
        folderExitTask?.cancel()
        folderExitTask = nil
        cancelFolderEdgeTimer()
        cancelMergeAndEdgeTimers()
        activeNode = nil
        sourceFolderId = nil
        springLoadedFolderId = nil
        reorderTargetIndex = nil
        isFolderHiddenForExtraction = false
        activeFolderItemsPerPage = nil
        springLoadedOriginTileRect = .zero
        hasEnteredSpringLoadedFolderCard = false
        isSpringLoadedCardRectReady = false
        springOpenedAt = .distantPast
        minDistanceToSpringFolderCard = .greatestFiniteMagnitude
        cursor.location = .zero
    }
}

extension LaunchpadManager {
    func addApp(_ appId: String, toFolder folderId: UUID) {
        dropNode("app:\(appId)", onto: "folder:\(folderId.uuidString)")
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
