#if DEBUG || CAPTURE_PROBE
import Darwin

/// Test builds only. Why the rehearsal guard ended a run: one fixed code per condition.
package enum GuardCause: String, CaseIterable, Sendable {
    // The watch: covers and start times, every 20 ms.
    case windowsUnreadable = "windows-unreadable"
    case coverProcessUnreadable = "cover-process-unreadable", coverProcessGone = "cover-process-gone"
    case coverProcessReplaced = "cover-process-replaced"
    case appProcessUnreadable = "app-process-unreadable", appProcessGone = "app-process-gone"
    case appProcessReplaced = "app-process-replaced"
    case coverMissing = "cover-missing", coverOwner = "cover-owner", coverLayer = "cover-layer", coverMoved = "cover-moved"
    // The list: also before every image, event and paid request.
    case listProcessUnreadable = "list-process-unreadable", listProcessGone = "list-process-gone"
    case listProcessReplaced = "list-process-replaced"
    case listPathUnreadable = "list-path-unreadable", listPathChanged = "list-path-changed"
    case listBundleChanged = "list-bundle-changed"
    case listFileUnreadable = "list-file-unreadable", listFileChanged = "list-file-changed"
    case listDigestUnreadable = "list-digest-unreadable"
    // Images, and the window list read before a key.
    case shareOwnerUnreadable = "share-owner-unreadable", shareOwner = "share-owner", shareMissing = "share-missing"
    case captureWindowsUnreadable = "capture-windows-unreadable", captureWindowGone = "capture-window-gone"
    case keyWindowsUnreadable = "key-windows-unreadable"
}

/// One cause with small numbers only. Nothing here can hold a name, a path or typed text.
package struct GuardLoss: Equatable, Sendable {
    package let cause: GuardCause
    package var entry: Int?          // Place in the list, or among the covers in ascending window number.
    package var dx: Int?, dy: Int?   // A moved cover: points from the screen it covered best.
    package init(_ cause: GuardCause, entry: Int? = nil, dx: Int? = nil, dy: Int? = nil) {
        self.cause = cause; self.entry = entry; self.dx = dx; self.dy = dy
    }
}

/// The kernel's start time of a process, in microseconds. A failed call differs from an ended process.
package enum Kernel {
    package enum Start: Equatable { case at(Int64), gone, unread }
    package static func start(_ pid: pid_t) -> Start {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride, query = [CTL_KERN,KERN_PROC,KERN_PROC_PID,pid]
        guard sysctl(&query,4,&info,&size,nil,0) == 0 else { return errno == ESRCH ? .gone : .unread }
        guard size > 0, info.kp_proc.p_pid == pid, Int32(info.kp_proc.p_stat) != SZOMB else { return .gone }
        let time = info.kp_proc.p_un.__p_starttime
        return .at(Int64(time.tv_sec) * 1_000_000 + Int64(time.tv_usec))
    }
}
#endif
