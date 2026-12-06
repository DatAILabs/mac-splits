import AppKit
import Carbon.HIToolbox
import SwiftUI

extension ZoneLayout {
    /// Stands in for "draw a new layout" as the last card of the picker.
    static let blank = ZoneLayout(id: "new", name: "", root: .leaf, isBuiltin: true)
    var isBlank: Bool { id == Self.blank.id }
}

final class LayoutPickerModel: ObservableObject {
    @Published var selection = 0
    let layouts: [ZoneLayout]
    let currentID: String
    let displayName: String
    /// Thumbnail shape: the display's own aspect ratio, so ultrawide layouts read as ultrawide.
    let aspect: CGFloat

    static let columns = 4

    var onApply: ((ZoneLayout) -> Void)?
    var onEdit: ((ZoneLayout) -> Void)?
    var onClose: (() -> Void)?

    init(layouts: [ZoneLayout], currentID: String, screen: NSScreen) {
        self.layouts = layouts + [.blank]
        self.currentID = currentID
        displayName = screen.localizedName
        aspect = min(max(screen.frame.width / screen.frame.height, 1.3), 2.6)
        selection = self.layouts.firstIndex { $0.id == currentID } ?? 0
    }

    var selected: ZoneLayout { layouts[selection] }

    func move(by offset: Int) {
        selection = min(max(selection + offset, 0), layouts.count - 1)
    }

    func activate(_ layout: ZoneLayout) {
        layout.isBlank ? onEdit?(layout) : onApply?(layout)
    }
}

private struct LayoutPickerView: View {
    @ObservedObject var model: LayoutPickerModel

    private static let cardWidth: CGFloat = 168
    private static let spacing: CGFloat = 16

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Text("Zone layouts").font(.system(size: 17, weight: .bold))
                Spacer()
                Text(model.displayName).foregroundStyle(.secondary)
            }
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.fixed(Self.cardWidth), spacing: Self.spacing), count: LayoutPickerModel.columns),
                        spacing: Self.spacing
                    ) {
                        ForEach(Array(model.layouts.enumerated()), id: \.element.id) { index, layout in
                            LayoutCard(
                                layout: layout,
                                aspect: model.aspect,
                                isSelected: index == model.selection,
                                isCurrent: layout.id == model.currentID,
                                onApply: { model.activate(layout) },
                                onEdit: { model.onEdit?(layout) }
                            )
                            .id(layout.id)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: model.selection) { _, _ in
                    withAnimation(.snappy(duration: 0.15)) { proxy.scrollTo(model.selected.id) }
                }
            }
            HStack(spacing: 18) {
                KeyCap(key: "Arrows", label: "move")
                KeyCap(key: "Return", label: "apply")
                KeyCap(key: "E", label: "edit")
                KeyCap(key: "N", label: "new")
                KeyCap(key: "Esc", label: "close")
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    static var contentWidth: CGFloat {
        CGFloat(LayoutPickerModel.columns) * cardWidth + CGFloat(LayoutPickerModel.columns - 1) * spacing + 16 + 48
    }
}

private struct LayoutCard: View {
    let layout: ZoneLayout
    let aspect: CGFloat
    let isSelected: Bool
    let isCurrent: Bool
    let onApply: () -> Void
    let onEdit: () -> Void

    private static let width: CGFloat = 168

    var body: some View {
        VStack(spacing: 8) {
            ZStack(alignment: .topTrailing) {
                thumbnail
                    .frame(width: Self.width - 20, height: (Self.width - 20) / aspect)
                    .padding(10)
                    .background(.white.opacity(isSelected ? 0.2 : 0.08), in: RoundedRectangle(cornerRadius: 16))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16)
                            .strokeBorder(isSelected ? Color.white : Color.white.opacity(0.16), lineWidth: isSelected ? 3 : 1)
                    }
                    .shadow(color: isSelected ? Color.accentColor.opacity(0.6) : .clear, radius: 14)
                if !layout.isBlank {
                    Button(action: onEdit) {
                        Image(systemName: "pencil").frame(width: 16, height: 16)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .accessibilityLabel("Edit \(layout.name)")
                    .padding(6)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onApply)

            HStack(spacing: 4) {
                if isCurrent { Image(systemName: "checkmark") }
                Text(layout.isBlank ? "New layout" : layout.name).lineLimit(1)
            }
            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
        }
        .frame(width: Self.width)
    }

    @ViewBuilder
    private var thumbnail: some View {
        if layout.isBlank {
            Image(systemName: "plus").font(.system(size: 26, weight: .light)).foregroundStyle(.secondary)
        } else {
            GeometryReader { proxy in
                ForEach(layout.zones) { zone in
                    let frame = Self.thumbnailFrame(for: zone, in: proxy.size)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(.white.opacity(isSelected ? 0.4 : 0.28))
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                }
            }
        }
    }

    /// Where a zone sits inside a thumbnail of the given size, with a small gap between zones.
    /// Kept out of the view body: inline, the arithmetic makes the type checker give up.
    private static func thumbnailFrame(for zone: Zone, in size: CGSize) -> CGRect {
        let gap: CGFloat = 3
        let width = max(zone.rect.width * size.width - gap, 1)
        let height = max(zone.rect.height * size.height - gap, 1)
        let x = zone.rect.minX * size.width + gap / 2
        let y = zone.rect.minY * size.height + gap / 2
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

private struct KeyCap: View {
    let key: String
    let label: String

    var body: some View {
        HStack(spacing: 6) {
            Text(key)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
            Text(label)
        }
    }
}

/// Glass panel that takes keyboard input without activating Splits.
private final class PickerPanel: NSPanel {
    var onKey: ((NSEvent) -> Void)?

    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown { onKey?(event) } else { super.sendEvent(event) }
    }

    override func resignKey() {
        super.resignKey()
        onResign?()
    }

    var onResign: (() -> Void)?
}

/// The entry point for zones: pick a layout for a display, or jump into editing one.
final class LayoutPickerController {
    private static let inset: CGFloat = 28
    private static let maxHeight: CGFloat = 640

    private var panel: PickerPanel?
    private var catchers: [DismissCatcher] = []
    private var model: LayoutPickerModel?

    var isVisible: Bool { panel != nil }

    /// Opens the picker for `screen`. `onApply` and `onEdit` receive the display and the layout.
    func present(
        on screen: NSScreen,
        onApply: @escaping (NSScreen, ZoneLayout) -> Void,
        onEdit: @escaping (NSScreen, ZoneLayout) -> Void
    ) {
        close()
        let model = LayoutPickerModel(
            layouts: ZoneCatalog.all(), currentID: ZoneCatalog.layout(for: screen).id, screen: screen
        )
        model.onApply = { [weak self] layout in self?.close(); onApply(screen, layout) }
        model.onEdit = { [weak self] layout in self?.close(); onEdit(screen, layout) }
        model.onClose = { [weak self] in self?.close() }
        self.model = model

        catchers = NSScreen.screens.map { screen in
            let catcher = DismissCatcher(screen: screen)
            catcher.onClick = { [weak self] in self?.close() }
            catcher.orderFrontRegardless()
            return catcher
        }

        let visible = screen.workArea
        let width = LayoutPickerViewMetrics.panelWidth + Self.inset * 2
        let height = min(Self.maxHeight, visible.height - 120) + Self.inset * 2
        let panel = PickerPanel(
            contentRect: NSRect(x: visible.midX - width / 2, y: visible.midY - height / 2, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.onKey = { [weak self] in self?.handleKey($0) }
        panel.onResign = { [weak self] in self?.close() }

        let glass = NSGlassEffectView()
        glass.cornerRadius = 34
        glass.contentView = NSHostingView(rootView: LayoutPickerView(model: model))
        glass.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Self.inset),
            glass.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Self.inset),
            glass.topAnchor.constraint(equalTo: container.topAnchor, constant: Self.inset),
            glass.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -Self.inset),
        ])
        panel.contentView = container
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        panel?.onResign = nil
        panel?.orderOut(nil)
        panel = nil
        model = nil
        catchers.forEach { $0.orderOut(nil) }
        catchers.removeAll()
    }

    private func handleKey(_ event: NSEvent) {
        guard let model else { return }
        switch Int(event.keyCode) {
        case kVK_LeftArrow: model.move(by: -1)
        case kVK_RightArrow: model.move(by: 1)
        case kVK_UpArrow: model.move(by: -LayoutPickerModel.columns)
        case kVK_DownArrow: model.move(by: LayoutPickerModel.columns)
        case kVK_Return, kVK_ANSI_KeypadEnter: model.activate(model.selected)
        case kVK_Escape: close()
        case kVK_ANSI_E: if !model.selected.isBlank { model.onEdit?(model.selected) }
        case kVK_ANSI_N: model.onEdit?(.blank)
        default: break
        }
    }
}

/// Width of the picker's content, kept next to the view that defines it.
private enum LayoutPickerViewMetrics {
    static var panelWidth: CGFloat { LayoutPickerView.contentWidth }
}
