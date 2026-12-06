import SwiftUI

/// Layout constants shared by the view and the panel that hosts it.
enum SwitcherLayout {
    static let cardWidth: CGFloat = 152
    static let cardSpacing: CGFloat = 16
    static let horizontalPadding: CGFloat = 28
    static let height: CGFloat = 284
    static let cornerRadius: CGFloat = 34
    /// Clear margin around the glass so its rim and shadow are not clipped by the window edge.
    static let inset: CGFloat = 28
    static let maxGlassWidth: CGFloat = 1180

    /// Height of everything in the by-display style that is not the tiles: search bar, selected
    /// title, key hints, padding and the gaps between them.
    static let displaysChrome: CGFloat = 190

    /// The area for the display tiles: the arrangement's aspect ratio, as large as fits.
    static func tileArea(forDisplays frames: [CGRect], maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        guard let first = frames.first else { return CGSize(width: maxWidth, height: maxHeight) }
        let bounds = frames.dropFirst().reduce(first) { $0.union($1) }
        let aspect = bounds.width / max(bounds.height, 1)
        let width = min(maxWidth, maxHeight * aspect)
        return CGSize(width: width, height: width / aspect)
    }

    static func width(forCards count: Int, maxWidth: CGFloat) -> CGFloat {
        let cards = CGFloat(max(count, 3))
        let natural = cards * cardWidth + (cards - 1) * cardSpacing + horizontalPadding * 2
        return min(natural, maxWidth, maxGlassWidth)
    }
}

struct SwitcherView: View {
    @ObservedObject var model: SwitcherModel
    let onPick: (Int) -> Void

    var body: some View {
        let windows = model.visible
        VStack(spacing: 16) {
            SwitcherSearchBar(model: model, count: windows.count)
            strip(windows)
            footer
            hints
        }
        .padding(.horizontal, SwitcherLayout.horizontalPadding)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func strip(_ windows: [WindowEntry]) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: SwitcherLayout.cardSpacing) {
                    ForEach(Array(windows.enumerated()), id: \.element.id) { index, entry in
                        WindowCard(entry: entry, isSelected: index == model.selection)
                            .id(entry.id)
                            .onTapGesture { onPick(index) }
                    }
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 8)
            }
            .overlay {
                if windows.isEmpty {
                    Text("No windows match").font(.system(size: 15)).foregroundStyle(.secondary)
                }
            }
            .onChange(of: model.selection) { _, _ in scroll(proxy) }
            .onChange(of: model.query) { _, _ in scroll(proxy) }
        }
        .frame(height: 124)
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        guard let id = model.selected?.id else { return }
        withAnimation(.snappy(duration: 0.18)) { proxy.scrollTo(id, anchor: .center) }
    }

    private var footer: some View {
        VStack(spacing: 2) {
            Text(model.selected?.displayTitle ?? " ")
                .font(.system(size: 20, weight: .semibold))
                .lineLimit(1)
            Text(model.selected?.detail ?? " ")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
    }

    private var hints: some View {
        HStack(spacing: 18) {
            KeyHint(key: "Tab", label: "next")
            KeyHint(key: "Shift Tab", label: "back")
            KeyHint(key: "A–Z", label: "search")
            KeyHint(key: "Return", label: "open")
            KeyHint(key: "`", label: "layout")
            KeyHint(key: "Esc", label: "cancel")
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
    }
}

private struct WindowCard: View {
    let entry: WindowEntry
    let isSelected: Bool

    var body: some View {
        Image(nsImage: entry.icon)
            .resizable()
            .scaledToFit()
            .frame(width: 60, height: 60)
            .frame(width: SwitcherLayout.cardWidth, height: 96)
            .background(.white.opacity(isSelected ? 0.18 : 0.08), in: RoundedRectangle(cornerRadius: 16))
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(isSelected ? Color.white : Color.white.opacity(0.16), lineWidth: isSelected ? 3 : 1)
            }
            .shadow(color: isSelected ? Color.accentColor.opacity(0.7) : .clear, radius: 18)
            .opacity(entry.location == .here || isSelected ? 1 : 0.6)
            .scaleEffect(isSelected ? 1.06 : 1)
            .animation(.snappy(duration: 0.14), value: isSelected)
    }
}

struct KeyHint: View {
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

/// The query field at the top of either switcher style.
struct SwitcherSearchBar: View {
    @ObservedObject var model: SwitcherModel
    let count: Int

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
            if model.isSearching {
                Text(model.query).foregroundStyle(.primary)
                Rectangle().fill(.primary).frame(width: 1.5, height: 16)
            } else {
                Text("Type to search").foregroundStyle(.secondary)
            }
            Spacer()
            Text(count == 1 ? "1 window" : "\(count) windows").foregroundStyle(.secondary)
        }
        .font(.system(size: 14, weight: .medium))
        .padding(.horizontal, 14)
        .frame(height: 34)
        .background(.white.opacity(0.1), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.18)))
    }
}

/// Picks the view for the current style.
struct SwitcherRoot: View {
    @ObservedObject var model: SwitcherModel
    let onPick: (Int) -> Void

    var body: some View {
        switch model.style {
        case .strip: SwitcherView(model: model, onPick: onPick)
        case .displays: DisplaysSwitcherView(model: model, onPick: onPick)
        }
    }
}
