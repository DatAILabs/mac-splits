// Draws the Splits app icon: a glass tile holding a row of panes of different widths, the way
// the scroller lays windows out. Run through scripts/make-icon.sh, which turns the PNG into an .icns.
import AppKit

let size: CGFloat = 1024
let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png"

/// macOS icon tile: the grid leaves a margin around the shape so the system shadow has room.
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tileRadius: CGFloat = 185

/// Pane widths in tile fractions, a deliberate mix of thick and thin cards; the tallest is the focused one.
/// The last runs off the tile's edge: the row goes on.
let panes: [(width: CGFloat, focused: Bool)] = [(0.26, false), (0.34, true), (0.17, false), (0.30, false)]
let paneGap: CGFloat = 26
let paneInset: CGFloat = 92
let paneRadius: CGFloat = 54

let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
    guard let context = NSGraphicsContext.current?.cgContext else { return false }
    let colourSpace = CGColorSpaceCreateDeviceRGB()

    func gradient(_ colours: [NSColor], locations: [CGFloat]? = nil) -> CGGradient {
        CGGradient(colorsSpace: colourSpace, colors: colours.map(\.cgColor) as CFArray, locations: locations)!
    }

    // Soft shadow under the tile.
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -22), blur: 46, color: NSColor.black.withAlphaComponent(0.4).cgColor)
    NSColor.black.setFill()
    NSBezierPath(roundedRect: tile, xRadius: tileRadius, yRadius: tileRadius).fill()
    context.restoreGState()

    // Tile body: deep indigo at the bottom rising to cyan.
    let tilePath = NSBezierPath(roundedRect: tile, xRadius: tileRadius, yRadius: tileRadius)
    context.saveGState()
    tilePath.addClip()
    context.drawLinearGradient(
        gradient([NSColor(red: 0.13, green: 0.10, blue: 0.42, alpha: 1), NSColor(red: 0.16, green: 0.38, blue: 0.82, alpha: 1),
                  NSColor(red: 0.36, green: 0.80, blue: 0.95, alpha: 1)], locations: [0, 0.55, 1]),
        start: CGPoint(x: tile.midX, y: tile.minY), end: CGPoint(x: tile.midX, y: tile.maxY), options: []
    )
    // A bright bloom from the top left, like light on glass.
    context.drawRadialGradient(
        gradient([NSColor.white.withAlphaComponent(0.38), NSColor.white.withAlphaComponent(0)]),
        startCenter: CGPoint(x: tile.minX + 180, y: tile.maxY - 120), startRadius: 0,
        endCenter: CGPoint(x: tile.minX + 180, y: tile.maxY - 120), endRadius: 520, options: []
    )

    // The row of panes, running off the right edge to say "there is more of it".
    let usable = tile.width - paneInset * 2
    var x = tile.minX + paneInset
    for pane in panes {
        let width = usable * pane.width
        let height = pane.focused ? tile.height - 2 * 150 : tile.height - 2 * 200
        let rect = CGRect(x: x, y: tile.midY - height / 2, width: width, height: height)
        let path = NSBezierPath(roundedRect: rect, xRadius: paneRadius, yRadius: paneRadius)

        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -10), blur: 26, color: NSColor.black.withAlphaComponent(0.28).cgColor)
        NSColor.white.withAlphaComponent(pane.focused ? 0.3 : 0.2).setFill()
        path.fill()
        context.restoreGState()

        context.saveGState()
        path.addClip()
        context.drawLinearGradient(
            gradient([NSColor.white.withAlphaComponent(pane.focused ? 0.62 : 0.4), NSColor.white.withAlphaComponent(pane.focused ? 0.14 : 0.06)]),
            start: CGPoint(x: rect.midX, y: rect.maxY), end: CGPoint(x: rect.midX, y: rect.minY), options: []
        )
        context.restoreGState()

        NSColor.white.withAlphaComponent(pane.focused ? 0.95 : 0.6).setStroke()
        path.lineWidth = pane.focused ? 6 : 4
        path.stroke()
        x += width + paneGap
    }
    context.restoreGState()

    // Rim light around the tile.
    NSColor.white.withAlphaComponent(0.45).setStroke()
    tilePath.lineWidth = 3
    tilePath.stroke()
    return true
}

guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
      let png = bitmap.representation(using: .png, properties: [:])
else {
    FileHandle.standardError.write(Data("could not render the icon\n".utf8))
    exit(1)
}
try png.write(to: URL(fileURLWithPath: output))
