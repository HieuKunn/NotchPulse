import AppKit
import Defaults
import SwiftUI

struct DockPreviewView: View {
    @ObservedObject var viewModel: DockPreviewViewModel
    @Default(.dockPreviewShowTitles) private var showTitles
    @Default(.dockPreviewShowCloseButton) private var showCloseButton
    @Default(.dockPreviewSize) private var previewSize

    @State private var hoveredCardId: CGWindowID? = nil

    private var isVerticalLayout: Bool {
        viewModel.dockPosition == .left || viewModel.dockPosition == .right
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isVerticalLayout ? 4 : 8) {
            // Header: App identity & window count (ONLY displayed for horizontal / bottom dock layout)
            if !isVerticalLayout {
                HStack(spacing: 8) {
                    if let icon = viewModel.appIcon {
                        Image(nsImage: icon)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 18, height: 18)
                    }

                    Text(viewModel.appName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)

                    Spacer(minLength: 8)

                    if viewModel.windows.count > 1 {
                        Text("\(viewModel.windows.count)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(.quaternary, in: Capsule())
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
            }

            // Body: Window cards
            if isVerticalLayout {
                // Vertical layout when Dock is Left/Right
                if viewModel.windows.count <= 3 {
                    VStack(spacing: 6) {
                        ForEach(viewModel.windows) { item in
                            windowThumbnailCard(for: item)
                        }
                    }
                    .padding(8)
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(spacing: 6) {
                            ForEach(viewModel.windows) { item in
                                windowThumbnailCard(for: item)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .frame(maxHeight: 520)
                    .padding(8)
                }
            } else {
                // Horizontal layout when Dock is Bottom
                if viewModel.windows.count <= 4 {
                    HStack(alignment: .top, spacing: 6) {
                        ForEach(viewModel.windows) { item in
                            windowThumbnailCard(for: item)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        HStack(alignment: .top, spacing: 6) {
                            ForEach(viewModel.windows) { item in
                                windowThumbnailCard(for: item)
                            }
                        }
                        .padding(.horizontal, 2)
                    }
                    .frame(maxWidth: 880)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }
        }
        // Native panel chrome & corner curvature are provided directly by AppKit's NSGlassEffectView / NSVisualEffectView
        .fixedSize()
    }

    @ViewBuilder
    private func windowThumbnailCard(for item: DockWindowItem) -> some View {
        let isHovered = (hoveredCardId == item.id)
        let cardWidth = previewSize.thumbnailWidth
        let cardHeight = cardWidth * 0.62

        Button {
            viewModel.onSelectWindow?(item)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                // Native window capture preview (preserves real macOS window corners & chrome directly, no custom borders)
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let thumb = item.thumbnail {
                            Image(nsImage: thumb)
                                .resizable()
                                .scaledToFit()
                                .shadow(color: Color.black.opacity(0.20), radius: 6, y: 2)
                        } else {
                            // Minimal native fallback when Screen Recording preview is unavailable
                            ZStack {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(.quaternary)

                                VStack(spacing: 6) {
                                    if let icon = viewModel.appIcon {
                                        Image(nsImage: icon)
                                            .resizable()
                                            .scaledToFit()
                                            .frame(width: 34, height: 34)
                                    } else {
                                        Image(systemName: "macwindow")
                                            .font(.title)
                                            .foregroundStyle(.secondary)
                                    }
                                    if item.isMinimized {
                                        Label(loc("Minimized"), systemImage: "arrow.down.right.and.arrow.up.left")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .frame(width: cardWidth, height: cardHeight)

                    // Native quick-close badge on hover
                    if showCloseButton && isHovered {
                        Button {
                            viewModel.onCloseWindow?(item)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.title3)
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color(nsColor: .systemRed))
                                .shadow(color: Color.black.opacity(0.25), radius: 2, y: 1)
                        }
                        .buttonStyle(.plain)
                        .padding(4)
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                    }
                }

                // Window Title (always shown in vertical layout, or according to user preference)
                if showTitles || isVerticalLayout {
                    Text(item.title.isEmpty ? viewModel.appName : item.title)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: cardWidth, alignment: .leading)
                        .padding(.horizontal, 2)
                }
            }
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear))
            )
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(.easeInOut(duration: 0.10)) {
                hoveredCardId = inside ? item.id : nil
            }
        }
    }
}
