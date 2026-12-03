import AppKit
import Defaults
import SwiftUI

/// Classic macOS Launchpad folder popup: strictly 3x3 (9 icons per page) cleanly fitted
/// inside a frosted glass rounded square with horizontal pagination, inline title editing,
/// reordering apps inside the folder, and dragging an app outside to extract it.
struct LaunchpadFolderOverlayView: View {
    let folder: LaunchpadFolderItem
    let iconSize: CGFloat
    let showLabels: Bool
    let canvasSize: CGSize
    var isHiddenGestureHost: Bool = false
    var onOpenApp: (LaunchpadAppItem) -> Void
    var onRequestTrash: (LaunchpadAppItem) -> Void
    var onDismiss: () -> Void

    @ObservedObject var manager: LaunchpadManager
    @ObservedObject var dragCoordinator: LaunchpadDragCoordinator
    @ObservedObject var windowController: LaunchpadWindowController

    @State private var folderTitle: String = ""
    @State private var cardRectInCanvas: CGRect = .zero
    @State private var isMouseSwipingFolder = false
    @FocusState private var isTitleFocused: Bool

    private let folderColumns: Int = 3
    private let folderRows: Int = 3
    private let itemsPerPage: Int = LaunchpadManager.folderItemsPerPage

    private var squareCardSize: CGFloat {
        let maxByScreen = min(canvasSize.width * 0.72, canvasSize.height * 0.64)
        let ideal = max(460, min(600, maxByScreen))
        return ideal.rounded()
    }

    private func slotLayoutMetrics(
        cardSize: CGFloat,
        hasMultiplePages: Bool
    ) -> (
        horizontalPadding: CGFloat,
        topPadding: CGFloat,
        bottomPadding: CGFloat,
        colSpacing: CGFloat,
        rowSpacing: CGFloat,
        cellWidth: CGFloat,
        cellHeight: CGFloat
    ) {
        let horizontalPadding: CGFloat = 28
        let topPadding: CGFloat = 26
        let bottomPadding: CGFloat = hasMultiplePages ? 44 : 26
        let colSpacing: CGFloat = 12
        let rowSpacing: CGFloat = 10

        let gridWidth = max(240, cardSize - horizontalPadding * 2)
        let gridHeight = max(240, cardSize - topPadding - bottomPadding)
        let cellWidth = (gridWidth - colSpacing * CGFloat(folderColumns - 1)) / CGFloat(folderColumns)
        let cellHeight = (gridHeight - rowSpacing * CGFloat(folderRows - 1)) / CGFloat(folderRows)
        return (horizontalPadding, topPadding, bottomPadding, colSpacing, rowSpacing, cellWidth, cellHeight)
    }

    private var displayApps: [LaunchpadAppItem] {
        guard !isHiddenGestureHost,
              dragCoordinator.isDragging,
              let activeApp = dragCoordinator.activeNode?.asApp
        else {
            return folder.items
        }

        let isInternalReorder = (dragCoordinator.sourceFolderId == folder.id && !dragCoordinator.isFolderHiddenForExtraction)
        let isSpringLoadedTarget = (dragCoordinator.springLoadedFolderId == folder.id)
        guard isInternalReorder || isSpringLoadedTarget else {
            return folder.items
        }

        let remaining = folder.items.filter { $0.id != activeApp.id }
        if let targetIndex = dragCoordinator.reorderTargetIndex {
            let clamped = max(0, min(targetIndex, remaining.count))
            var result = remaining
            result.insert(activeApp, at: clamped)
            return result
        }
        return isSpringLoadedTarget ? (remaining + [activeApp]) : folder.items
    }

    private var folderPages: [[LaunchpadAppItem]] {
        let apps = displayApps
        guard !apps.isEmpty else { return [[]] }
        var result: [[LaunchpadAppItem]] = []
        var idx = 0
        while idx < apps.count {
            let end = min(idx + itemsPerPage, apps.count)
            result.append(Array(apps[idx..<end]))
            idx = end
        }
        return result
    }

    private var clampedPageIndex: Int {
        max(0, min(manager.activeFolderPageIndex, max(0, folderPages.count - 1)))
    }

    var body: some View {
        let isEditingTitle = isTitleFocused || manager.isEditingMode
        let cardSize = squareCardSize
        let pages = folderPages
        let hasMultiplePages = pages.count > 1

        // Exact 3x3 layout math so all 3 rows (both icon AND text label) always fit inside the square with zero overflow
        let layout = slotLayoutMetrics(cardSize: cardSize, hasMultiplePages: hasMultiplePages)

        // Reserve exact vertical budget for label + VStack spacing + tile padding inside each of the 3 rows
        let labelOverhead: CGFloat = showLabels ? 30 : 6
        let maxIconByHeight = (layout.cellHeight - labelOverhead) / 1.06
        let maxIconByWidth = layout.cellWidth * 0.66
        let fittedFolderIconSize = max(44, min(iconSize, min(maxIconByHeight, maxIconByWidth))).rounded(.down)

        ZStack {
            Color.black.opacity(0.24)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    commitTitle()
                    onDismiss()
                }

            VStack(spacing: 20) {
                // Classic macOS floating white title centered above the folder square
                HStack(spacing: 8) {
                    TextField(loc("Folder Name"), text: $folderTitle)
                        .textFieldStyle(.plain)
                        .focusEffectDisabled()
                        .font(.largeTitle.weight(.light))
                        .foregroundStyle(Color.white)
                        .shadow(color: isEditingTitle ? .clear : Color.black.opacity(0.45), radius: 3, y: 1)
                        .multilineTextAlignment(.center)
                        .focused($isTitleFocused)
                        .onSubmit {
                            commitTitle()
                            isTitleFocused = false
                        }
                        .onChange(of: isTitleFocused) { _, focused in
                            if !focused { commitTitle() }
                        }

                    if isEditingTitle && !folderTitle.isEmpty {
                        Button {
                            folderTitle = ""
                            isTitleFocused = true
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, isEditingTitle ? 18 : 24)
                .padding(.vertical, 6)
                .background {
                    if isEditingTitle {
                        Capsule(style: .continuous)
                            .fill(.regularMaterial)
                            .overlay(
                                Capsule(style: .continuous)
                                    .stroke(Color(nsColor: .separatorColor), lineWidth: 0.75)
                            )
                            .environment(\.colorScheme, .dark)
                    }
                }
                .frame(maxWidth: 420)

                // Classic 3x3 paginated rounded glass folder square
                ZStack(alignment: .bottom) {
                    // Horizontal page carousel inside the folder square
                    FolderCarouselOffsetContainer(
                        swipeState: windowController.folderSwipeState,
                        baseOffset: -CGFloat(clampedPageIndex) * cardSize
                    ) {
                        HStack(spacing: 0) {
                            ForEach(Array(pages.enumerated()), id: \.offset) { _, pageApps in
                                LazyVGrid(
                                    columns: Array(
                                        repeating: GridItem(.fixed(layout.cellWidth), spacing: layout.colSpacing),
                                        count: folderColumns
                                    ),
                                    alignment: .leading,
                                    spacing: layout.rowSpacing
                                ) {
                                    ForEach(pageApps, id: \.id) { app in
                                        let node = LaunchpadNode.app(app)

                                        LaunchpadTileView(
                                            node: node,
                                            iconSize: fittedFolderIconSize,
                                            showLabel: showLabels,
                                            isEditingMode: manager.isEditingMode,
                                            isMergeTarget: false,
                                            isBeingDragged: dragCoordinator.activeNode?.id == node.id,
                                            isKeyboardHighlighted: false,
                                            sourceFolderId: folder.id,
                                            slotWidth: layout.cellWidth,
                                            onOpenApp: onOpenApp,
                                            onOpenFolder: { _ in },
                                            onRequestTrash: onRequestTrash,
                                            manager: manager,
                                            dragCoordinator: dragCoordinator
                                        )
                                        .frame(width: layout.cellWidth, height: layout.cellHeight, alignment: .top)
                                    }
                                }
                                .animation(.spring(response: 0.30, dampingFraction: 0.84), value: pageApps.map(\.id))
                                .padding(.horizontal, layout.horizontalPadding)
                                .padding(.top, layout.topPadding)
                                .padding(.bottom, layout.bottomPadding)
                                .frame(width: cardSize, height: cardSize, alignment: .topLeading)
                            }
                        }
                        .frame(width: cardSize * CGFloat(max(1, pages.count)), alignment: .leading)
                    }
                    .frame(width: cardSize, height: cardSize, alignment: .leading)
                    .clipped()

                    // Classic white page indicator dots inside the bottom of the folder square when > 9 apps
                    if hasMultiplePages {
                        HStack(spacing: 8) {
                            ForEach(0..<pages.count, id: \.self) { idx in
                                Button {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                        manager.activeFolderPageIndex = idx
                                        windowController.folderSwipeState.offset = 0
                                    }
                                } label: {
                                    Circle()
                                        .fill(idx == clampedPageIndex ? Color.white : Color.white.opacity(0.35))
                                        .frame(width: 7, height: 7)
                                        .padding(3)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.bottom, 14)
                    }
                }
                .frame(width: cardSize, height: cardSize)
                .background(
                    RoundedRectangle(cornerRadius: 34, style: .continuous)
                        .fill(.ultraThinMaterial)
                        .environment(\.colorScheme, .dark)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 34, style: .continuous)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 0.75)
                        .environment(\.colorScheme, .dark)
                )
                .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
                .onTapGesture {
                    if isTitleFocused {
                        commitTitle()
                        isTitleFocused = false
                    }
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 16, coordinateSpace: .local)
                        .onChanged { value in
                            guard hasMultiplePages,
                                  !dragCoordinator.isDragging,
                                  !windowController.isLaunchpadDragActive else {
                                return
                            }
                            if !isMouseSwipingFolder {
                                guard abs(value.translation.width) >= abs(value.translation.height) * 1.25 else {
                                    return
                                }
                                isMouseSwipingFolder = true
                            }
                            windowController.applyFolderHorizontalSwipe(rawDeltaX: value.translation.width)
                        }
                        .onEnded { value in
                            guard isMouseSwipingFolder,
                                  !dragCoordinator.isDragging,
                                  !windowController.isLaunchpadDragActive else {
                                isMouseSwipingFolder = false
                                windowController.folderSwipeState.offset = 0
                                return
                            }
                            windowController.commitFolderHorizontalSwipe(
                                deltaX: value.translation.width,
                                predictedDeltaX: value.predictedEndTranslation.width,
                                cardWidth: cardSize
                            )
                            DispatchQueue.main.async {
                                isMouseSwipingFolder = false
                            }
                        }
                )
                .shadow(color: Color.black.opacity(0.32), radius: 32, y: 14)
                .background(
                    GeometryReader { geo in
                        Color.clear
                            .onAppear {
                                let rect = geo.frame(in: .named("LaunchpadCanvas"))
                                cardRectInCanvas = rect
                                syncDeterministicSlotFrames(cardRect: rect)
                            }
                            .onChange(of: geo.frame(in: .named("LaunchpadCanvas"))) { _, rect in
                                cardRectInCanvas = rect
                                syncDeterministicSlotFrames(cardRect: rect)
                            }
                    }
                )
            }
            .padding(40)
            .transition(.scale(scale: 0.92).combined(with: .opacity))
        }
        .onAppear {
            folderTitle = folder.name
            manager.clampActiveFolderPageIndex()
            windowController.folderSwipeState.offset = 0
            syncDeterministicSlotFrames(cardRect: cardRectInCanvas)
        }
        .onChange(of: folder.name) { _, newName in
            if !isTitleFocused {
                folderTitle = newName
            }
        }
        .onChange(of: folder.items) { _, _ in
            manager.clampActiveFolderPageIndex()
            syncDeterministicSlotFrames(cardRect: cardRectInCanvas)
        }
        .onChange(of: manager.activeFolderPageIndex) { _, _ in
            syncDeterministicSlotFrames(cardRect: cardRectInCanvas)
        }
        .onChange(of: dragCoordinator.isDragging) { _, _ in
            syncDeterministicSlotFrames(cardRect: cardRectInCanvas)
        }
        .onChange(of: dragCoordinator.springLoadedFolderId) { _, _ in
            syncDeterministicSlotFrames(cardRect: cardRectInCanvas)
        }
        .onDisappear {
            commitTitle()
            windowController.folderSwipeState.offset = 0
        }
    }

    private func commitTitle() {
        manager.renameFolder(folderId: folder.id, name: folderTitle)
    }

    private func syncDeterministicSlotFrames(cardRect: CGRect) {
        guard !isHiddenGestureHost, !cardRect.isEmpty else { return }

        let cardSize = squareCardSize
        let restingOrigin = CGPoint(
            x: cardRect.midX - cardSize / 2,
            y: cardRect.midY - cardSize / 2
        )
        let restingCardRect = CGRect(origin: restingOrigin, size: CGSize(width: cardSize, height: cardSize))
        dragCoordinator.updateFolderCardFrame(restingCardRect)

        let isInternal = (dragCoordinator.sourceFolderId == folder.id && !dragCoordinator.isFolderHiddenForExtraction)
        let isSpringTarget = (dragCoordinator.springLoadedFolderId == folder.id)
        let remainingApps: [LaunchpadAppItem]
        if (isInternal || isSpringTarget), let activeApp = dragCoordinator.activeNode?.asApp {
            remainingApps = folder.items.filter { $0.id != activeApp.id }
        } else {
            remainingApps = folder.items
        }

        let pageIdx = clampedPageIndex
        let start = pageIdx * itemsPerPage
        guard start < remainingApps.count else {
            dragCoordinator.updateTileFrames(
                orderedIds: [],
                frames: [:],
                baseIndexOffset: start,
                folderItemsPerPage: itemsPerPage
            )
            return
        }

        let end = min(start + itemsPerPage, remainingApps.count)
        let pageSlice = Array(remainingApps[start..<end])
        let layout = slotLayoutMetrics(cardSize: cardSize, hasMultiplePages: folderPages.count > 1)

        var frames: [String: CGRect] = [:]
        frames.reserveCapacity(pageSlice.count)
        for (idx, app) in pageSlice.enumerated() {
            let col = idx % folderColumns
            let row = idx / folderColumns
            let x = restingOrigin.x + layout.horizontalPadding + CGFloat(col) * (layout.cellWidth + layout.colSpacing)
            let y = restingOrigin.y + layout.topPadding + CGFloat(row) * (layout.cellHeight + layout.rowSpacing)
            frames["app:\(app.id)"] = CGRect(x: x, y: y, width: layout.cellWidth, height: layout.cellHeight)
        }

        dragCoordinator.updateTileFrames(
            orderedIds: pageSlice.map { "app:\($0.id)" },
            frames: frames,
            baseIndexOffset: start,
            folderItemsPerPage: itemsPerPage
        )
    }
}

/// Isolates 120Hz swipe offset inside an open folder so tiles never re-evaluate during trackpad/mouse swipes.
private struct FolderCarouselOffsetContainer<Content: View>: View {
    @ObservedObject var swipeState: LaunchpadSwipeState
    let baseOffset: CGFloat
    let content: Content

    init(
        swipeState: LaunchpadSwipeState,
        baseOffset: CGFloat,
        @ViewBuilder content: () -> Content
    ) {
        self.swipeState = swipeState
        self.baseOffset = baseOffset
        self.content = content()
    }

    var body: some View {
        content
            .offset(x: baseOffset + swipeState.offset)
    }
}
