import SwiftUI

/// The by-display switcher: each display drawn where it sits, holding its own windows.
struct DisplaysSwitcherView: View {
    @ObservedObject var model: SwitcherModel
    let onPick: (Int) -> Void

    var body: some View {
        let list = model.visible
        VStack(spacing: 14) {
            SwitcherSearchBar(model: model, count: list.count)
            ZStack(alignment: .topLeading) {
                ForEach(model.groups) { group in
                    DisplayTile(group: group, list: list, selection: model.selection, isActive: model.selectedDisplay == group.id, onPick: onPick)
                }
            }
            .frame(width: model.tileArea.width, height: model.tileArea.height)
            VStack(spacing: 2) {
                Text(model.selected?.displayTitle ?? " ")
                    .font(.system(size: 20, weight: .semibold))
                    .lineLimit(1)
                Text([model.selected?.detail, model.selectedDisplayName].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 18) {
                KeyHint(key: "Tab", label: "next on this display")
                KeyHint(key: "Arrows", label: "change display")
                KeyHint(key: "A–Z", label: "search")
                KeyHint(key: "Return", label: "open")
                KeyHint(key: "`", label: "layout")
                KeyHint(key: "Esc", label: "cancel")
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, SwitcherLayout.horizontalPadding)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct DisplayTile: View {
    let group: SwitcherModel.DisplayGroup
    let list: [WindowEntry]
    let selection: Int
    let isActive: Bool
    let onPick: (Int) -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(group.name).font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(group.windowIndices.count == 1 ? "1 window" : "\(group.windowIndices.count) windows")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            if group.windowIndices.isEmpty {
                Text("No windows")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    // Spaces run left to right as Mission Control orders them, each with its windows stacked.
                    ScrollView([.horizontal, .vertical], showsIndicators: false) {
                        HStack(alignment: .top, spacing: 8) {
                            ForEach(group.sections) { section in
                                SpaceColumn(section: section, list: list, selection: selection, onPick: onPick)
                            }
                        }
                        .padding(4)
                    }
                    .onAppear { proxy.scrollTo(selection, anchor: .center) }
                    .onChange(of: selection) { _, new in
                        if group.windowIndices.contains(new) { withAnimation(.snappy(duration: 0.15)) { proxy.scrollTo(new, anchor: .center) } }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: group.tile.width, height: group.tile.height, alignment: .topLeading)
        .background(.black.opacity(isActive ? 0.28 : 0.18), in: shape)
        .overlay { shape.strokeBorder(.white.opacity(isActive ? 0.85 : 0.2), lineWidth: isActive ? 2 : 1) }
        .shadow(color: isActive ? Color.accentColor.opacity(0.5) : .clear, radius: 20)
        .opacity(isActive || !group.windowIndices.isEmpty ? 1 : 0.7)
        .position(x: group.tile.midX, y: group.tile.midY)
    }
}

/// One Space's windows on a display, stacked under the Space's name.
private struct SpaceColumn: View {
    private static let width: CGFloat = 184

    let section: SwitcherModel.SpaceSection
    let list: [WindowEntry]
    let selection: Int
    let onPick: (Int) -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(section.isCurrent ? Color.accentColor : .clear)
                    .frame(width: 6, height: 6)
                Text(section.name)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text("\(section.windowIndices.count)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            ForEach(section.windowIndices, id: \.self) { index in
                WindowRow(entry: list[index], isSelected: index == selection)
                    .id(index)
                    .onTapGesture { onPick(index) }
            }
        }
        .padding(8)
        .frame(width: Self.width, alignment: .topLeading)
        .background(.white.opacity(section.isCurrent ? 0.08 : 0.035), in: shape)
        .overlay { shape.strokeBorder(.white.opacity(section.isCurrent ? 0.28 : 0.1), lineWidth: 1) }
    }
}

private struct WindowRow: View {
    let entry: WindowEntry
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: entry.icon)
                .resizable()
                .scaledToFit()
                .frame(width: 24, height: 24)
            Text(entry.displayTitle)
                .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(height: 36)
        .background(.white.opacity(isSelected ? 0.2 : 0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isSelected ? Color.white : Color.white.opacity(0.14), lineWidth: isSelected ? 2.5 : 1)
        }
        .shadow(color: isSelected ? Color.accentColor.opacity(0.7) : .clear, radius: 10)
        .opacity(entry.location == .here || isSelected ? 1 : 0.6)
        .animation(.snappy(duration: 0.12), value: isSelected)
    }
}
