import AppKit
import CoreGraphics

// choreo <script>: performs a scripted sequence of mouse and keyboard actions with human-looking, eased motion,
// for recording the Splits film. One command per line; coordinates are points from the top left of the main display.
//   move X Y MS            glide the cursor
//   down | up              press or release the left button
//   drag X Y MS            glide with the button held (shift flag applied while `shift down` is active)
//   click X Y              move quickly and click
//   shift down|up          hold or release the shift key
//   mod NAME down|up       hold or release option|control|command|shift
//   key CODE [mod,mod]     tap a key with modifiers held
//   sleep MS
//   # comment
let flagFor: [String: (CGEventFlags, CGKeyCode)] = [
    "shift": (.maskShift, 56), "control": (.maskControl, 59), "option": (.maskAlternate, 58), "command": (.maskCommand, 55),
    "fn": (.maskSecondaryFn, 63),
]
var held: CGEventFlags = []
var position = CGEvent(source: nil)?.location ?? .zero
var buttonDown = false

func post(_ type: CGEventType, _ point: CGPoint, button: CGMouseButton = .left) {
    let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
    event?.flags = held
    event?.post(tap: .cghidEventTap)
}
func pause(_ ms: Double) { Thread.sleep(forTimeInterval: ms / 1000) }
func ease(_ t: Double) -> Double { t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2 }

func glide(to target: CGPoint, ms: Double) {
    let from = position, steps = max(Int(ms / 8), 1)
    // a slight arc, so the path never looks ruled
    let normal = CGPoint(x: -(target.y - from.y), y: target.x - from.x)
    let length = max(hypot(normal.x, normal.y), 1)
    let bow = min(length * 0.04, 24)
    for step in 1...steps {
        let t = ease(Double(step) / Double(steps))
        let arc = sin(t * .pi) * bow
        let point = CGPoint(
            x: from.x + (target.x - from.x) * t + normal.x / length * arc,
            y: from.y + (target.y - from.y) * t + normal.y / length * arc
        )
        post(buttonDown ? .leftMouseDragged : .mouseMoved, point)
        position = point
        pause(8)
    }
    post(buttonDown ? .leftMouseDragged : .mouseMoved, target)
    position = target
}

func setModifier(_ name: String, down: Bool) {
    guard let (flag, code) = flagFor[name] else { return }
    if down { held.insert(flag) } else { held.remove(flag) }
    let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
    event?.flags = held
    event?.type = .flagsChanged
    event?.post(tap: .cghidEventTap)
    pause(40)
}

let lines = (try! String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)).split(separator: "\n")
for raw in lines {
    let line = raw.trimmingCharacters(in: .whitespaces)
    if line.isEmpty || line.hasPrefix("#") { continue }
    let p = line.split(separator: " ").map(String.init)
    switch p[0] {
    case "move": glide(to: CGPoint(x: Double(p[1])!, y: Double(p[2])!), ms: Double(p[3])!)
    case "drag": glide(to: CGPoint(x: Double(p[1])!, y: Double(p[2])!), ms: Double(p[3])!)
    case "down": buttonDown = true; post(.leftMouseDown, position); pause(60)
    case "up": post(.leftMouseUp, position); buttonDown = false; pause(60)
    case "click":
        glide(to: CGPoint(x: Double(p[1])!, y: Double(p[2])!), ms: 350)
        buttonDown = true; post(.leftMouseDown, position); pause(70); post(.leftMouseUp, position); buttonDown = false; pause(80)
    case "shift": setModifier("shift", down: p[1] == "down")
    case "mod": setModifier(p[1], down: p[2] == "down")
    case "key":
        let code = CGKeyCode(UInt16(p[1])!)
        var flags = held
        if p.count > 2 { for name in p[2].split(separator: ",") { if let f = flagFor[String(name)]?.0 { flags.insert(f) } } }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
            pause(down ? 70 : 50)
        }
    case "sleep": pause(Double(p[1])!)
    default: FileHandle.standardError.write(Data("unknown command: \(line)\n".utf8))
    }
}
