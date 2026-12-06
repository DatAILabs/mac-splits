import AppKit
import SwiftUI

/// Editing state for one layout on one display.
final class ZoneEditorModel: ObservableObject {
    @Published var root: ZoneNode
    @Published var name: String
    /// The custom layout being overwritten, or nil when saving creates a new one.
    let existingID: String?
    /// The usable area of the display, in the editor window's top-left coordinates.
    let area: CGRect
    var onSave: ((ZoneEditorModel) -> Void)?
    var onDelete: ((ZoneEditorModel) -> Void)?
    var onCancel: (() -> Void)?

    init(layout: ZoneLayout, area: CGRect) {
        root = layout.root
        name = layout.isBuiltin && !layout.name.isEmpty ? "\(layout.name) copy" : layout.name
        existingID = layout.isBuiltin ? nil : layout.id
        self.area = area
    }

    var canSave: Bool { !name.trimmingCharacters(in: .whitespaces).isEmpty }
    var canRemoveZones: Bool { root.leafCount > 1 }
}

private struct ZoneEditorView: View {
    @ObservedObject var model: ZoneEditorModel

    private let gap = ZoneLayout.editorGap
    private let handleThickness: CGFloat = 28

    var body: some View {
        let area = model.area.insetBy(dx: gap / 2, dy: gap / 2)
        let geometry = model.root.geometry(in: area)

        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.4)

            ForEach(Array(geometry.leaves.enumerated()), id: \.element.path) { index, leaf in
                tile(number: index + 1, leaf: leaf)
            }
            ForEach(geometry.dividers, id: \.path) { divider in
                handle(for: divider)
            }
            toolbar
                .position(x: model.area.midX, y: model.area.maxY - 56)
        }
        .coordinateSpace(name: "canvas")
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onExitCommand { model.onCancel?() }
    }

    private func tile(number: Int, leaf: ZoneNode.Leaf) -> some View {
        let rect = leaf.rect.insetBy(dx: gap / 2, dy: gap / 2)
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return VStack(spacing: 14) {
            Text("\(number)")
                .font(.system(size: 20, weight: .semibold))
                .frame(width: 46, height: 46)
                .background(.white.opacity(0.2), in: Circle())
            Text("\(Int(rect.width)) × \(Int(rect.height))")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
            HStack(spacing: 8) {
                tileButton("rectangle.split.2x1", "Split into columns") {
                    model.root = model.root.splitting(at: leaf.path, along: .columns)
                }
                tileButton("rectangle.split.1x2", "Split into rows") {
                    model.root = model.root.splitting(at: leaf.path, along: .rows)
                }
                tileButton("xmark", "Remove zone") {
                    model.root = model.root.removing(at: leaf.path)
                }
                .disabled(!model.canRemoveZones)
            }
        }
        .foregroundStyle(.white)
        .frame(width: rect.width, height: rect.height)
        .glassEffect(.clear, in: shape)
        .overlay { shape.strokeBorder(.white.opacity(0.28), lineWidth: 1) }
        .offset(x: rect.minX, y: rect.minY)
    }

    private func tileButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 20, height: 20)
        }
        .buttonStyle(.glass)
        .accessibilityLabel(label)
        .help(label)
    }

    private func handle(for divider: ZoneNode.Divider) -> some View {
        let isColumns = divider.axis == .columns
        let rect = divider.rect
        let position = isColumns
            ? CGPoint(x: rect.minX + rect.width * divider.ratio, y: rect.midY)
            : CGPoint(x: rect.midX, y: rect.minY + rect.height * divider.ratio)
        let size = isColumns
            ? CGSize(width: handleThickness, height: rect.height)
            : CGSize(width: rect.width, height: handleThickness)

        return Capsule()
            .fill(.white.opacity(0.9))
            .frame(width: isColumns ? 6 : 72, height: isColumns ? 72 : 6)
            .shadow(color: .accentColor.opacity(0.8), radius: 8)
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .pointerStyle(isColumns ? .columnResize : .rowResize)
            .position(position)
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named("canvas")).onChanged { value in
                    let ratio = isColumns
                        ? (value.location.x - rect.minX) / rect.width
                        : (value.location.y - rect.minY) / rect.height
                    model.root = model.root.settingRatio(at: divider.path, to: ratio)
                }
            )
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            TextField("Layout name", text: $model.name)
                .textFieldStyle(.plain)
                .padding(.horizontal, 14)
                .frame(width: 240, height: 34)
                .background(.white.opacity(0.14), in: Capsule())
            Button("Cancel") { model.onCancel?() }
                .buttonStyle(.glass)
            if model.existingID != nil {
                Button("Delete", role: .destructive) { model.onDelete?(model) }
                    .buttonStyle(.glass)
            }
            Button("Save") { model.onSave?(model) }
                .buttonStyle(.glassProminent)
                .disabled(!model.canSave)
        }
        .padding(12)
        .glassEffect(.regular, in: Capsule())
    }
}

private final class EditorWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

/// Full-screen editor for one display's layout: drag dividers, split zones, remove zones.
final class ZoneEditorController {
    private var window: NSWindow?

    /// Opens the editor over `screen`, starting from `layout`. `onFinish` runs after a save or delete.
    func present(on screen: NSScreen, layout: ZoneLayout, onFinish: @escaping (_ chosen: ZoneLayout?) -> Void) {
        close()
        let frame = screen.frame
        let visible = screen.workArea
        let area = CGRect(
            x: visible.minX - frame.minX,
            y: frame.maxY - visible.maxY,
            width: visible.width,
            height: visible.height
        )
        let model = ZoneEditorModel(layout: layout, area: area)
        model.onCancel = { [weak self] in self?.close() }
        model.onSave = { [weak self] model in
            let id = model.existingID ?? "custom-\(UUID().uuidString)"
            let name = model.name.trimmingCharacters(in: .whitespaces)
            LayoutStore.shared.saveCustomLayout(id: id, name: name, root: model.root)
            self?.close()
            onFinish(ZoneLayout(id: id, name: name, root: model.root, isBuiltin: false))
        }
        model.onDelete = { [weak self] model in
            if let id = model.existingID { LayoutStore.shared.deleteCustomLayout(id: id) }
            self?.close()
            onFinish(nil)
        }

        let window = EditorWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ZoneEditorView(model: model))
        window.setFrame(frame, display: true)
        self.window = window

        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func close() {
        window?.orderOut(nil)
        window = nil
    }
}
