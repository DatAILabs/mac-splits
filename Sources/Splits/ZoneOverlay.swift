import AppKit
import SwiftUI

/// What the overlay draws on one display: zone frames in the overlay's own coordinates.
final class ZoneOverlayModel: ObservableObject {
    struct Tile: Identifiable {
        let id: Int
        let rect: CGRect
        /// What the tile is called under its number, where that is more useful than the number alone.
        var name: String? = nil
    }

    @Published var tiles: [Tile] = []
    /// The zones the cursor is over: several when it sits on the border between them, which
    /// offers them as one combined zone.
    @Published var activeZones: Set<Int> = []

    /// The combined area when more than one zone is active, in the overlay's own coordinates.
    var merged: CGRect? {
        let active = tiles.filter { activeZones.contains($0.id) }
        guard active.count > 1 else { return nil }
        return active.dropFirst().reduce(active[0].rect) { $0.union($1.rect) }
    }
}

private struct ZoneOverlayView: View {
    @ObservedObject var model: ZoneOverlayModel

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(model.tiles) { tile in
                let isActive = model.activeZones.contains(tile.id)
                let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
                ZStack {
                    VStack(spacing: 10) {
                        Text("\(tile.id)")
                            .font(.system(size: isActive ? 22 : 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 46, height: 46)
                            .background(.white.opacity(isActive ? 0.28 : 0.16), in: Circle())
                        if let name = tile.name {
                            Text(name)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                        }
                    }
                    if isActive, model.merged == nil {
                        Text("\(Int(tile.rect.width)) × \(Int(tile.rect.height))")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .glassEffect(.regular, in: Capsule())
                            .frame(maxHeight: .infinity, alignment: .bottom)
                            .padding(.bottom, 18)
                    }
                }
                .frame(width: tile.rect.width, height: tile.rect.height)
                .glassEffect(isActive ? .regular.tint(.accentColor.opacity(0.5)) : .clear, in: shape)
                .overlay { shape.strokeBorder(.white.opacity(isActive ? 0.75 : 0.2), lineWidth: isActive ? 2 : 1) }
                .offset(x: tile.rect.minX, y: tile.rect.minY)
                .animation(.snappy(duration: 0.12), value: isActive)
            }
            if let merged = model.merged {
                let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
                Text("\(model.activeZones.count) zones · \(Int(merged.width)) × \(Int(merged.height))")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: Capsule())
                    .padding(.bottom, 18)
                    .frame(width: merged.width, height: merged.height, alignment: .bottom)
                    .overlay { shape.strokeBorder(.white, style: StrokeStyle(lineWidth: 3, dash: [10, 7])) }
                    .offset(x: merged.minX, y: merged.minY)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Click-through full-screen panels that draw the zones of the layout on each display.
final class ZoneOverlayController {
    private struct Entry {
        let panel: NSPanel
        let model: ZoneOverlayModel
        let frames: [Int: CGRect]
    }

    private var entries: [NSScreen: Entry] = [:]

    var isShowing: Bool { !entries.isEmpty }

    /// Shows the zones on `screen` only, moving them if the cursor has crossed to another display.
    /// Cheap enough to call on every drag event. `choices` replaces the layout's zones, for a picker
    /// that offers something else (the columns of a row), `names` labelling them.
    func show(on screen: NSScreen, choices: [Int: CGRect]? = nil, names: [Int: String] = [:]) {
        for (other, entry) in entries where other != screen {
            entry.panel.orderOut(nil)
            entries[other] = nil
        }
        guard entries[screen] == nil else { return }

        let frames = choices ?? ZoneCatalog.layout(for: screen).frames(on: screen)
        let model = ZoneOverlayModel()
        model.tiles = frames.map { id, frame in
            // Screen coordinates (bottom left) to the panel's view coordinates (top left).
            let local = CGRect(
                x: frame.minX - screen.frame.minX,
                y: screen.frame.maxY - frame.maxY,
                width: frame.width,
                height: frame.height
            )
            return ZoneOverlayModel.Tile(id: id, rect: local, name: names[id])
        }.sorted { $0.id < $1.id }
        let panel = makePanel(for: screen, model: model)
        panel.orderFrontRegardless()
        entries[screen] = Entry(panel: panel, model: model, frames: frames)
    }

    func hide() {
        entries.values.forEach { $0.panel.orderOut(nil) }
        entries.removeAll()
    }

    /// Highlights the zone under `point` (AppKit screen coordinates), or the zones it straddles,
    /// and returns the frame to snap to: the union of those zones.
    @discardableResult
    func highlight(at point: CGPoint) -> CGRect? {
        var hit: CGRect?
        for (screen, entry) in entries {
            var active: Set<Int> = []
            if screen.frame.contains(point) {
                active = Set(ZoneHit.zones(at: point, in: entry.frames, gap: Settings.shared.zoneGap))
                let rects = active.compactMap { entry.frames[$0] }
                hit = rects.dropFirst().reduce(rects.first) { $0?.union($1) }
            }
            if entry.model.activeZones != active { entry.model.activeZones = active }
        }
        return hit
    }

    private func makePanel(for screen: NSScreen, model: ZoneOverlayModel) -> NSPanel {
        let panel = NSPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.animationBehavior = .none
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: ZoneOverlayView(model: model))
        return panel
    }
}
