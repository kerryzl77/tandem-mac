#if DEBUG || CAPTURE_PROBE
import AppKit
import Foundation
import TandemInput

// Reads the live desktop. Numbers only: names and titles are never read.
extension CaptureProbe {
    @MainActor package final class LiveDesktop {
        let launch:Launch
        private let displays = Displays.all(), interesting:Set<Int>
        package init(_ launch:Launch) {
            _ = NSApplication.shared             // Without it NSWindow.windowNumber(at:) returns 0.
            self.launch = launch
            interesting = launch.covers.union(launch.windows.keys)
        }
        private func rows() -> [[String:Any]]? { CGWindowListCopyWindowInfo([.optionOnScreenOnly],kCGNullWindowID) as? [[String:Any]] }
        private func window(_ row:[String:Any]) -> (Int,Window)? {
            guard let n = row[kCGWindowNumber as String] as? Int, let owner = row[kCGWindowOwnerPID as String] as? Int32,
                  let layer = row[kCGWindowLayer as String] as? Int, let b = row[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation:b) else { return nil }
            return (n,Window(owner:owner,layer:layer,bounds:bounds))
        }
        func scene() -> Scene {
            var s = Scene()
            s.front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            s.at = NSWindow.windowNumber(at:Displays.toAppKit(launch.target.point),belowWindowWithWindowNumber:0)
            let rows = rows()
            s.unlisted = rows == nil
            for row in rows ?? [] { if let (n,w) = window(row), interesting.contains(n) { s.windows[n] = w } }
            for pid in [launch.coverPID]+launch.processes.keys {
                switch Kernel.start(pid) {
                case .at(let time): s.started[pid] = time
                case .gone: break
                case .unread: s.unread.insert(pid)
                }
            }
            s.displays = Displays.all()
            return s
        }
        func preflightLoss() -> Loss? { launch.loss(scene(),displays:displays,role:.preflight) }
        /// Covers, screens, processes, listed windows and front app, by the rehearsal column of the contract.
        package func rehearsalLoss() -> Loss? { launch.loss(scene(),displays:displays,role:.rehearsal(own:getpid())) }
        // Every other on-screen window that crosses the target, front to back.
        func overlaps() -> [Overlap] {
            let all = (rows() ?? []).compactMap(window)
            guard let place = all.firstIndex(where:{ $0.0 == launch.target.window }) else { return [] }
            return all.enumerated().compactMap { i,w in
                i != place && w.1.bounds.intersects(all[place].1.bounds)
                    ? Overlap(layer:w.1.layer,bounds:w.1.bounds,above:i < place,cover:w.1.owner == launch.coverPID) : nil
            }
        }
    }
}
#endif
