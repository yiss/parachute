import AppKit
import ParachuteKit

/// The windows on screen, front to back (Parachute's own left out).
enum WindowList {
    static func current() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var out: [WindowInfo] = []
        for (z, w) in list.enumerated() {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.width > 40, rect.height > 40,
                  let pid = w[kCGWindowOwnerPID as String] as? Int32
            else { continue }
            let app = w[kCGWindowOwnerName as String] as? String ?? ""
            if app == "Parachute" { continue }
            let id = ScreenGeometry.display(containing: rect)
            out.append(WindowInfo(windowID: w[kCGWindowNumber as String] as? UInt32 ?? 0, pid: pid, app: app,
                                  title: w[kCGWindowName as String] as? String ?? "", frame: rect,
                                  z: z, display: id, focused: pid == frontPID && out.allSatisfy { $0.pid != pid }))
            if out.count >= 30 { break }
        }
        return out
    }

    @MainActor static func displays() -> [DisplayInfo] {
        NSScreen.screens.map { s in
            let id = ScreenGeometry.displayID(s)
            let g = ScreenGeometry.globalRect(fromCocoa: s.frame)
            return DisplayInfo(id: id, frame: g, scale: s.backingScaleFactor, isMain: s.frame.origin == .zero)
        }
    }
}
