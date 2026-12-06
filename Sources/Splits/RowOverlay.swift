import AppKit
import SwiftUI

final class RowOverlayModel: ObservableObject {
    struct Tab: Identifiable {
        /// The insertion index, which is unique per slot.
        let id: Int
        /// Horizontal position in the overlay's own coordinates.
        let x: CGFloat
        let pin: StripSlot.Pin
    }

    struct Pill: Identifiable {
        let id: Int
        let x: CGFloat
        let label: String
    }

    /// Slots for the ends of the row when an end is scrolled out of view.
    @Published var tabs: [Tab] = []
    @Published var activeIndex: Int?
    /// The gap opening in the row, in the overlay's own coordinates (origin top left).
    @Published var gap: CGRect?
    @Published var gapLabel = ""
    @Published var pills: [Pill] = []
    @Published var minimap: RowMinimap?
    var pillY: CGFloat = 0
    var areaMidY: CGFloat = 0
    /// Where the minimap bar sits, in the overlay's own coordinates (origin top left).
    var minimapRect = CGRect.zero
}

private struct RowOverlayView: View {
    @ObservedObject var model: RowOverlayModel

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.14)
            ForEach(model.pills) { pill in
                Text(pill.label)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .glassEffect(.clear, in: Capsule())
                    .position(x: pill.x, y: model.pillY)
            }
            if let gap = model.gap, gap.width > 4 {
                gapView(gap)
            }
            ForEach(model.tabs.filter { $0.id != model.activeIndex }) { tab in
                pinnedTab(tab)
            }
            if let minimap = model.minimap {
                minimapBar(minimap)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// The dashed placeholder the neighbouring windows have made room for.
    private func gapView(_ gap: CGRect) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return ZStack {
            shape.fill(LinearGradient(
                colors: [Color.accentColor.opacity(0.4), Color.accentColor.opacity(0.14)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ))
            shape.strokeBorder(.white.opacity(0.85), style: StrokeStyle(lineWidth: 2, dash: [10, 7]))
            if gap.width > 140 {
                VStack(spacing: 10) {
                    Image(systemName: "plus")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 64, height: 64)
                        .glassEffect(.regular.tint(.accentColor.opacity(0.6)), in: Circle())
                    Text(model.gapLabel)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                }
            }
        }
        .frame(width: gap.width, height: gap.height)
        .shadow(color: Color.accentColor.opacity(0.5), radius: 30)
        .position(x: gap.midX, y: gap.midY)
    }

    /// The whole row to scale, with the part on screen outlined and the drop point marked.
    private func minimapBar(_ minimap: RowMinimap) -> some View {
        let rect = model.minimapRect
        let inset = RowMinimap.trackInset
        let blockTop: CGFloat = 54
        let blockHeight: CGFloat = 36
        return ZStack(alignment: .topLeading) {
            HStack {
                Text("Whole row · \(minimap.windowCountAfterDrop) windows after the drop · \(Int(minimap.lengthAfterDrop.rounded())) pt")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("Aim at the bar to place it anywhere")
                    .font(.system(size: 12))
                    .opacity(0.8)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, inset)
            .padding(.top, 12)

            ForEach(minimap.blocks) { block in
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.white.opacity(0.16))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.white.opacity(0.28)))
                    .overlay {
                        if block.width > 44 {
                            Text(block.name)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .padding(.horizontal, 4)
                        }
                    }
                    .frame(width: block.width, height: blockHeight)
                    .offset(x: inset + block.x, y: blockTop)
            }

            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(.white.opacity(0.9), lineWidth: 2)
                .frame(width: minimap.viewportWidth, height: blockHeight + 10)
                .offset(x: inset + minimap.viewportX, y: blockTop - 5)

            if let markerX = minimap.markerX {
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: 4, height: blockHeight + 18)
                    .shadow(color: Color.accentColor, radius: 8)
                    .offset(x: inset + markerX - 2, y: blockTop - 9)
                Text("+ \(minimap.newName)")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .fixedSize()
                    .offset(x: min(max(inset + markerX + 6, inset), rect.width - inset - 140), y: 32)
            }
        }
        .frame(width: rect.width, height: rect.height, alignment: .topLeading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .position(x: rect.midX, y: rect.midY)
    }

    private func pinnedTab(_ tab: RowOverlayModel.Tab) -> some View {
        let isActive = model.activeIndex == tab.id
        return VStack(spacing: 10) {
            Image(systemName: "plus")
                .font(.system(size: isActive ? 24 : 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: isActive ? 60 : 44, height: isActive ? 60 : 44)
                .glassEffect(isActive ? .regular.tint(.accentColor.opacity(0.6)) : .clear, in: Circle())
            Text(tab.pin == .left ? "Start of row" : "End of row")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .glassEffect(isActive ? .regular.tint(.accentColor.opacity(0.5)) : .regular, in: Capsule())
        }
        .animation(.snappy(duration: 0.12), value: isActive)
        .position(x: tab.x, y: model.areaMidY)
    }
}

/// Click-through panel on one display that shows where a dragged window will join the row.
final class RowOverlayController {
    private var panel: NSPanel?
    private var model: RowOverlayModel?
    private var screen: NSScreen?

    var isShowing: Bool { panel != nil }

    /// Shows the overlay on `screen`, moving it if the cursor has crossed to another display.
    /// Only the slots for off-screen ends are drawn here; visible slots show as the opening gap.
    func show(on screen: NSScreen, slots: [StripSlot]) {
        if self.screen == screen, panel != nil { return }
        hide()
        let model = RowOverlayModel()
        let area = screen.workArea
        model.areaMidY = screen.frame.maxY - area.midY
        model.pillY = screen.frame.maxY - area.maxY + 28
        let bar = RowMinimap.frame(in: area)
        model.minimapRect = CGRect(
            x: bar.minX - screen.frame.minX, y: screen.frame.maxY - bar.maxY, width: bar.width, height: bar.height
        )
        model.tabs = slots.compactMap { slot in
            slot.pinned.map { RowOverlayModel.Tab(id: slot.index, x: StripLayout.drawX(slot.x, in: screen.frame) - screen.frame.minX, pin: $0) }
        }

        let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Ordered in and out without the window server's transform animation, which held the main thread for hundreds of ms.
        panel.animationBehavior = .none
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: RowOverlayView(model: model))
        panel.orderFrontRegardless()

        self.panel = panel
        self.model = model
        self.screen = screen
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
        model = nil
        screen = nil
    }

    /// Marks which slot a drop would use, which lights up an end-of-row tab if that is the one.
    func setActive(_ index: Int?) {
        if model?.activeIndex != index { model?.activeIndex = index }
    }

    /// Draws the whole-row bar, or removes it.
    func setMinimap(_ minimap: RowMinimap?) {
        if model?.minimap != minimap { model?.minimap = minimap }
    }

    /// Draws the gap and width labels the scroller reports, or clears them.
    func update(_ geometry: DropPreviewGeometry?, on screen: NSScreen) {
        guard let model, self.screen == screen else { return }
        func local(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX - screen.frame.minX, y: screen.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
        }
        guard let geometry else {
            model.gap = nil
            model.pills = []
            return
        }
        model.gap = local(geometry.gap)
        model.gapLabel = geometry.gapLabel
        model.pills = geometry.columns.enumerated().map { index, column in
            RowOverlayModel.Pill(id: index, x: local(column.visibleRect).midX, label: column.label)
        }
    }
}
