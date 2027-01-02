#if DEBUG || CAPTURE_PROBE
import CoreGraphics
import CryptoKit
import Foundation
import Security
import TandemInput

// launch.json, contract 2. See INTERFACE.md. Pure except for the result file and own CDHash at the end.
extension CaptureProbe {
    package struct Window: Equatable, Sendable { let owner:pid_t, layer:Int, bounds:CGRect }
    /// What is true now, as far as either launch needs to know.
    package struct Scene: Equatable, Sendable {
        var front:pid_t?, at:Int?                   // Front process, and the window under target.point
        var windows = [Int:Window]()                // On screen, by number. Unlisted numbers may be left out.
        var started = [pid_t:Int64]()               // Kernel start time in microseconds of every process that still runs
        var displays = [DisplayGeometry]()
        var unlisted = false, unread = Set<pid_t>() // No answer: the window list, and start times by process
    }
    /// What ended a run. `detail` is set for every guard-lost.
    package struct Loss: Equatable, Sendable {
        package let code:Code, detail:GuardLoss?
        package init(_ code:Code, _ detail:GuardLoss? = nil) { self.code = code; self.detail = detail }
    }
    package enum Role: Sendable { case preflight, rehearsal(own:pid_t) }

    package struct Launch: Sendable {
        package enum Bad: Error { case field }
        package struct Target: Sendable { let pid:pid_t, window:Int, point:CGPoint, control:CGRect }
        let windows:[Int:Window], processes:[pid_t:Int64]
        let covers:Set<Int>, coverPID:pid_t, coverStarted:Int64, coverLayer:Int, screens:Int
        let target:Target, field:Bool
        /// Window number to owning process: exactly what may be captured.
        package var captured:[UInt32:pid_t] { Dictionary(uniqueKeysWithValues:windows.map { (UInt32($0.key),$0.value.owner) }) }
        var targetBounds:CGRect { windows[target.window]!.bounds }

        private struct File: Decodable {
            struct Row: Decodable { let number:Int, layer:Int, bounds:[Double] }
            struct Process: Decodable { let pid:Int32, start_sec:Int64, start_usec:Int64, windows:[Row] }
            struct Covers: Decodable { let pid:Int32, start_sec:Int64, start_usec:Int64, layer:Int, windows:[Int] }
            struct Goal: Decodable { let pid:Int32, window:Int, point:[Double], control:[Double] }
            let contract:Int, processes:[Process], covers:Covers, screens:Int, target:Goal, measure:String?
        }
        package static func read(_ data:Data) throws -> Launch {
            guard data.count <= 65_536 else { throw Bad.field }
            let f = try JSONDecoder().decode(File.self,from:data)
            func need(_ ok:Bool) throws { if !ok { throw Bad.field } }
            func rect(_ v:[Double]) throws -> CGRect {
                try need(v.count == 4 && v.allSatisfy(\.isFinite) && v[2] > 0 && v[3] > 0)
                return CGRect(x:v[0],y:v[1],width:v[2],height:v[3])
            }
            func start(_ pid:Int32, _ s:Int64, _ u:Int64) throws -> Int64 {
                try need(pid > 1 && (1..<10_000_000_000).contains(s) && (0..<1_000_000).contains(u))
                return s*1_000_000+u
            }
            try need(f.contract == 2 && (1...5).contains(f.processes.count))
            var windows = [Int:Window](), processes = [pid_t:Int64]()
            for p in f.processes {
                try need(processes[p.pid] == nil && !p.windows.isEmpty)
                processes[p.pid] = try start(p.pid,p.start_sec,p.start_usec)
                for w in p.windows {
                    try need(w.number > 0 && w.number <= Int(UInt32.max) && windows[w.number] == nil)
                    windows[w.number] = Window(owner:p.pid,layer:w.layer,bounds:try rect(w.bounds))
                }
            }
            let c = f.covers, covers = Set(c.windows)
            try need((1...8).contains(f.screens) && c.windows.count == f.screens && covers.count == f.screens)
            try need(covers.allSatisfy { $0 > 0 && windows[$0] == nil } && processes[c.pid] == nil)
            let t = f.target, control = try rect(t.control)
            try need(t.point.count == 2 && t.point.allSatisfy(\.isFinite))
            guard let w = windows[t.window] else { throw Bad.field }
            let point = CGPoint(x:t.point[0],y:t.point[1])
            try need(w.owner == t.pid && w.bounds.contains(control) && control.contains(point))
            try need([nil,"capture","field"].contains(f.measure))
            return Launch(windows:windows,processes:processes,covers:covers,coverPID:c.pid,coverStarted:try start(c.pid,c.start_sec,c.start_usec),
                          coverLayer:c.layer,screens:f.screens,target:Target(pid:t.pid,window:t.window,point:point,control:control),field:f.measure == "field")
        }

        /// The one rule for what counts as lost. `displays` is the layout when the launch began.
        package func loss(_ s:Scene, displays:[DisplayGeometry], role:Role) -> Loss? {
            func guarding(_ cause:GuardCause, _ entry:Int? = nil) -> Loss { Loss(.guarding,GuardLoss(cause,entry:entry)) }
            switch role {
            case .preflight: if s.front != target.pid { return Loss(.foreground) }
            case .rehearsal(let own): guard let f = s.front, f == own || processes[f] != nil else { return Loss(.foreground) }
            }
            if s.unread.contains(coverPID) { return guarding(.coverProcessUnreadable) }
            if s.started[coverPID] != coverStarted { return guarding(s.started[coverPID] == nil ? .coverProcessGone : .coverProcessReplaced) }
            for (n,p) in processes.sorted(by:{ $0.key < $1.key }).enumerated() where s.started[p.key] != p.value {
                return guarding(s.unread.contains(p.key) ? .appProcessUnreadable : s.started[p.key] == nil ? .appProcessGone : .appProcessReplaced,n)
            }
            if s.unlisted { return guarding(.windowsUnreadable) }
            for (n,number) in covers.sorted().enumerated() {
                guard let w = s.windows[number] else { return guarding(.coverMissing,n) }
                guard w.owner == coverPID else { return guarding(.coverOwner,n) }
                guard w.layer == coverLayer else { return guarding(.coverLayer,n) }
            }
            guard s.displays.count == screens, s.displays == displays else { return Loss(.displays) }
            if let moved = moved(s,displays) { return Loss(.guarding,moved) }
            switch role {
            case .preflight:
                guard s.at == target.window, windows.allSatisfy({ s.windows[$0.key] == $0.value }) else { return Loss(.window) }
            case .rehearsal:
                guard windows.allSatisfy({ s.windows[$0.key] == nil || s.windows[$0.key]!.owner == $0.value.owner }) else { return Loss(.window) }
            }
            return nil
        }
        // One cover fills each screen. For the first one that is not filled: how far the nearest loose cover is from it.
        private func moved(_ s:Scene, _ displays:[DisplayGeometry]) -> GuardLoss? {
            let shown = covers.sorted().map { s.windows[$0]!.bounds }
            let screens = displays.map { CGRect(x:$0.x,y:$0.y,width:$0.widthPt,height:$0.heightPt) }
            guard let bare = screens.first(where:{ d in !shown.contains { $0.contains(d) } }) else { return nil }
            func far(_ r:CGRect) -> CGFloat { abs(r.minX-bare.minX)+abs(r.minY-bare.minY) }
            let near = shown.enumerated().filter { c in !screens.contains { c.element.contains($0) } }.min { far($0.element) < far($1.element) }
            return GuardLoss(.coverMoved,entry:near?.offset,dx:near.map { Self.points($0.element.minX-bare.minX) },dy:near.map { Self.points($0.element.minY-bare.minY) })
        }
        private static func points(_ v:CGFloat) -> Int { v.isFinite ? Int(max(-100_000,min(100_000,v.rounded()))) : 0 }
    }

    // MARK: The result file

    // `cause` and its numbers are there only after guard-lost. Readers of the other fields need no change.
    struct Result: Codable {
        let contract:Int, line:String, exit:Int32, cdhash:String, launch_sha256:String
        var cause:String?, cause_entry:Int?, cause_dx:Int?, cause_dy:Int?
    }
    package enum NoPass: String, Error { case missing, notPass = "not-pass", otherApp = "other-app", otherFile = "other-file" }
    package static func resultURL(_ launch:URL) -> URL { launch.appendingPathExtension("preflight.result") }
    package static func sha256(_ d:Data) -> String { SHA256.hash(data:d).map { String(format:"%02x",$0) }.joined() }
    /// This running app's own CDHash, or an empty string, which never matches.
    package static func ownCDHash() -> String {
        var me:SecCode?, file:SecStaticCode?, info:CFDictionary?
        guard SecCodeCopySelf([],&me) == errSecSuccess, let me, SecCodeCopyStaticCode(me,[],&file) == errSecSuccess, let file,
              SecCodeCopySigningInformation(file,[],&info) == errSecSuccess,
              let hash = (info as? [String:Any])?[kSecCodeInfoUnique as String] as? Data else { return "" }
        return hash.map { String(format:"%02x",$0) }.joined()
    }
    /// The rehearsal starts only after a PASS by this same app on these same bytes.
    package static func requirePass(for launch:Data, at url:URL, cdhash:String = ownCDHash()) throws {
        guard let d = try? Data(contentsOf:resultURL(url)), let r = try? JSONDecoder().decode(Result.self,from:d), r.contract == 2 else { throw NoPass.missing }
        guard r.exit == 0, r.line.hasPrefix("PASS ") else { throw NoPass.notPass }
        guard !cdhash.isEmpty, r.cdhash == cdhash else { throw NoPass.otherApp }
        guard r.launch_sha256 == sha256(launch) else { throw NoPass.otherFile }
    }
}
#endif
