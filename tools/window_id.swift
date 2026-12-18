// Prints the window number of Herdway's main window, for `screencapture -l`.
// Kept in the repo rather than written to /tmp on demand: tools/shot.sh used to invoke
// /tmp/herdway_winid.swift, which existed only on the machine that had once created it, so from a fresh
// clone the script silently reported "no window" and captured nothing.
//
//   swift tools/window_id.swift          # every window owned by a process called "Herdway"
//   swift tools/window_id.swift <pid>    # only that process's windows
//
// The pid form is what a capture should use whenever another copy may be open: matching on the owner's name
// alone also finds the installed app's window, and `screencapture -l` then photographs the wrong Herdway.
import CoreGraphics
import Foundation

let pid = CommandLine.arguments.dropFirst().first.flatMap { Int32($0) }
// Every window, not only those on screen: a copy launched in the background (`open -g`, `-herdway.background`) can own a
// window the window server does not count as on screen, which `.optionOnScreenOnly` dropped — every capture then
// reported "no window". `screencapture -l` photographs such a window all the same.
let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
var candidates: [(number: Int, area: Double)] = []
for w in list {
    guard let owner = w[kCGWindowOwnerName as String] as? String, owner == "Herdway",
          let num = w[kCGWindowNumber as String] as? Int,
          let bounds = w[kCGWindowBounds as String] as? [String: Any],
          let h = bounds["Height"] as? Double, h > 200, let width = bounds["Width"] as? Double else { continue }
    if let pid, (w[kCGWindowOwnerPID as String] as? Int32) != pid { continue }
    // Layer 0 only: a menu bar extra's panel or a status item's window can also be taller than 200 points.
    if let layer = w[kCGWindowLayer as String] as? Int, layer != 0 { continue }
    candidates.append((num, width * h))
}
// A scripted workspace with the palette open can also own a transparent 500-point layer-zero window.
// Keep window-server order across apps, but put the full workspace first when capturing a specific build.
if pid != nil { candidates.sort { $0.area > $1.area } }
for candidate in candidates { print(candidate.number) }
