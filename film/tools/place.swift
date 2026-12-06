import Foundation
// place <App> x y w h [animate] [front]: asks a demo app to put its window there (points from the top left of the main display).
let a = CommandLine.arguments
var info: [String: Any] = ["app": a[1], "x": Double(a[2])!, "y": Double(a[3])!, "w": Double(a[4])!, "h": Double(a[5])!]
if a.contains("animate") { info["animate"] = true }
if a.contains("front") { info["front"] = true }
DistributedNotificationCenter.default().postNotificationName(Notification.Name("us.taur.film.place"), object: nil, userInfo: info, deliverImmediately: true)
Thread.sleep(forTimeInterval: 0.15)
