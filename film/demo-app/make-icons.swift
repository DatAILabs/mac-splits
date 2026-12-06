import AppKit
// make-icons <outdir>: one 1024 px tile per demo app, a gradient with a white symbol, in the macOS icon grid.
let out = CommandLine.arguments[1]
let apps: [(String, String, NSColor, NSColor)] = [
    ("Atlas", "square.grid.2x2.fill", NSColor(red: 0.35, green: 0.45, blue: 1.0, alpha: 1), NSColor(red: 0.55, green: 0.25, blue: 0.9, alpha: 1)),
    ("Loop", "chevron.left.forwardslash.chevron.right", NSColor(red: 0.10, green: 0.75, blue: 0.75, alpha: 1), NSColor(red: 0.05, green: 0.35, blue: 0.65, alpha: 1)),
    ("Ledger", "chart.bar.fill", NSColor(red: 0.30, green: 0.85, blue: 0.45, alpha: 1), NSColor(red: 0.05, green: 0.50, blue: 0.40, alpha: 1)),
    ("Compose", "pencil.line", NSColor(red: 1.0, green: 0.62, blue: 0.25, alpha: 1), NSColor(red: 0.95, green: 0.30, blue: 0.35, alpha: 1)),
    ("Pulse", "waveform", NSColor(red: 1.0, green: 0.35, blue: 0.65, alpha: 1), NSColor(red: 0.45, green: 0.20, blue: 0.85, alpha: 1)),
]
let size: CGFloat = 1024
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
for (name, symbol, top, bottom) in apps {
    let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -22), blur: 44, color: NSColor.black.withAlphaComponent(0.35).cgColor)
        NSColor.black.setFill()
        NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185).fill()
        ctx.restoreGState()
        let path = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
        ctx.saveGState(); path.addClip()
        NSGradient(colors: [bottom, top])!.draw(in: tile, angle: 70)
        NSGradient(colors: [NSColor.white.withAlphaComponent(0.35), NSColor.white.withAlphaComponent(0)])!
            .draw(in: CGRect(x: tile.minX, y: tile.midY, width: tile.width, height: tile.height / 2), angle: -90)
        ctx.restoreGState()
        let config = NSImage.SymbolConfiguration(pointSize: 360, weight: .semibold)
        if let sym = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) {
            let tinted = NSImage(size: sym.size, flipped: false) { r in
                sym.draw(in: r); NSColor.white.set(); r.fill(using: .sourceAtop); return true
            }
            let scale = min(520 / tinted.size.width, 520 / tinted.size.height)
            let w = tinted.size.width * scale, h = tinted.size.height * scale
            tinted.draw(in: CGRect(x: size / 2 - w / 2, y: size / 2 - h / 2, width: w, height: h))
        }
        NSColor.white.withAlphaComponent(0.4).setStroke(); path.lineWidth = 3; path.stroke()
        return true
    }
    let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
}
