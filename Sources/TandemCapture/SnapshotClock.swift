import ScreenCaptureKit

enum SnapshotClock {
    static func time(_ sample: CMSampleBuffer) -> UInt64? {
        let box = CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:false) as? [[SCStreamFrameInfo:Any]]
        if let display = box?.first?[.displayTime] as? NSNumber { return display.uint64Value }
        // One-shot samples can omit the stream attachments. Their presentation
        // time is on the host clock. Never substitute the time of delivery.
        let pts = sample.presentationTimeStamp
        guard pts.isNumeric, pts.epoch == 0, pts > .zero else { return nil }
        let ticks = CMClockConvertHostTimeToSystemUnits(pts)
        return ticks <= mach_absolute_time() ? ticks : nil
    }
}
