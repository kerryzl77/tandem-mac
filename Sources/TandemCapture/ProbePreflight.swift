#if DEBUG || CAPTURE_PROBE
import AppKit
import Foundation
import TandemInput

// The preflight launch: arguments, log, result and exit. Contract in INTERFACE.md.
extension CaptureProbe {
    /// One new private file. The final line can be written once, from any thread.
    final class Log: @unchecked Sendable {
        private let lock = NSLock(), file:FileHandle, launch:URL, digest:String, cdhash:String
        private var over = false, cause:GuardLoss?
        init?(_ launch:URL, _ data:Data, cdhash:String) {
            let fd = Darwin.open(launch.appendingPathExtension("preflight.log").path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0o600)
            guard fd >= 0 else { return nil }
            file = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
            self.launch = launch; self.cdhash = cdhash; digest = sha256(data)
        }
        func line(_ s:String) { lock.withLock { if !over { try? file.write(contentsOf:Data((s+"\n").utf8)) } } }
        /// Why the guard was lost. Kept as soon as it is noticed, so the second thread's final line has it too.
        func lost(_ loss:GuardLoss) {
            lock.withLock {
                guard cause == nil, !over else { return }
                cause = loss
                let numbers = [("entry",loss.entry),("dx",loss.dx),("dy",loss.dy)].compactMap { name,n in n.map { " \(name)=\($0)" } }
                try? file.write(contentsOf:Data(("cause=\(loss.cause.rawValue)"+numbers.joined()+"\n").utf8))
            }
        }
        /// False when a final line was already written.
        @discardableResult func finish(_ s:String, _ code:Int32) -> Bool {
            lock.withLock {
                guard !over else { return false }
                over = true
                try? file.write(contentsOf:Data((s+"\n").utf8))
                let r = Result(contract:2,line:s,exit:code,cdhash:cdhash,launch_sha256:digest,
                               cause:cause?.cause.rawValue,cause_entry:cause?.entry,cause_dx:cause?.dx,cause_dy:cause?.dy), url = resultURL(launch), part = url.appendingPathExtension("part")
                if let d = try? JSONEncoder().encode(r), FileManager.default.createFile(atPath:part.path,contents:d,attributes:[.posixPermissions:0o600]) {
                    Darwin.rename(part.path,url.path)
                }
                return true
            }
        }
    }

    /// Exactly `--preflight /absolute/launch.json`. `make` turns the file into a source of captures
    /// that show only its listed windows. Never returns and never falls through to a normal launch.
    @MainActor package static func preflightAndExit(make:@MainActor (Data) throws -> (@MainActor () -> Capture)) -> Never {
        func setup(_ code:String) -> Never { FileHandle.standardOutput.write(Data("SETUP \(code)\n".utf8)); exit(2) }
        let a = CommandLine.arguments
        guard a.count == 3, a[1] == "--preflight", a[2].hasPrefix("/") else { setup("usage") }
        let url = URL(fileURLWithPath:a[2])
        guard let data = try? Data(contentsOf:url), let launch = try? Launch.read(data) else { setup("launch-file") }
        guard let log = Log(url,data,cdhash:ownCDHash()) else { setup("log-exists") }
        let me = if case .at(let time) = Kernel.start(getpid()) { time } else { Int64(0) }
        log.line("START contract=2 pid=\(getpid()) start_sec=\(me/1_000_000) start_usec=\(me%1_000_000)")
        func refuse(_ code:String) -> Never { log.finish("SETUP \(code)",2); exit(2) }
        guard CGPreflightScreenCaptureAccess() else { refuse("no-screen-access") }     // Reads only. Asks for nothing.
        let source:@MainActor () -> Capture
        do { source = try make(data) } catch { refuse("launch-file") }
        let desktop = LiveDesktop(launch), main = Displays.main
        NSApplication.shared.setActivationPolicy(.accessory)
        let env = live(launch,make:source,loss:{
            let loss = desktop.preflightLoss()
            if let detail = loss?.detail { log.lost(detail) }
            return loss?.code
        },pointer:{ Displays.toAppKit(NSEvent.mouseLocation) },
                       overlaps:desktop.overlaps,emit:{ log.line($0) },mapping:Mapping(shotW:Int(main.widthPt),shotH:Int(main.heightPt),display:main))
        let session = Session(env,limit:.seconds(launch.field ? 90 : 700),stuck:{ line in if log.finish(line,4) { _exit(4) } })
        signals(session)
        Task { @MainActor in
            let r = launch.field ? await field(session) : await measure(session,plans:Plan.full)
            log.finish(r.line,r.exit)
            exit(r.exit)
        }
        while true { RunLoop.main.run(mode:.default,before:.distantFuture) }
    }
}
#endif
