import AVFoundation
import UIKit

/// Renders actual current time directly into pooled pixel buffers, not a prerecorded video or a screen capture.
final class FrameRenderer {
    enum RenderError: Error { case pool, buffer, context, format, sample }
    private let width: Int
    private let height: Int
    private let pool: CVPixelBufferPool
    private var format: CMVideoFormatDescription?
    init(layout: ClockLayout) throws {
        width = layout.width; height = layout.height
        var pool: CVPixelBufferPool?
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault,
            [kCVPixelBufferPoolMinimumBufferCountKey as String: 3] as CFDictionary,
            attributes as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let pool else { throw RenderError.pool }
        self.pool = pool
    }
    func makeFrame(settings: ClockSettings, reading: ClockReading) throws -> CMSampleBuffer? {
        var buffer: CVPixelBuffer?
        let result = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool,
            [kCVPixelBufferPoolAllocationThresholdKey as String: 6] as CFDictionary, &buffer)
        if result == kCVReturnWouldExceedAllocationThreshold { return nil } // Drop; never accumulate latency.
        guard result == kCVReturnSuccess, let buffer else { throw RenderError.buffer }
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw RenderError.buffer }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
              bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
              space: CGColorSpaceCreateDeviceRGB(),
              bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else {
            throw RenderError.context
        }
        context.translateBy(x: 0, y: CGFloat(height)); context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        paint(context, settings: settings, reading: reading)
        UIGraphicsPopContext()
        if format == nil {
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                              formatDescriptionOut: &format) == noErr else { throw RenderError.format }
        }
        guard let format else { throw RenderError.format }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(settings.framesPerSecond)),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
              formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { throw RenderError.sample }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
    private func paint(_ context: CGContext, settings: ClockSettings, reading: ClockReading) {
        let w = CGFloat(width), h = CGFloat(height)
        context.setFillColor(UIColor(red: 0.047, green: 0.059, blue: 0.071, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let rows = settings.mode.rows(now: reading.epoch, target: settings.target.timeIntervalSince1970,
                                      zone: settings.timeZone)
        let highlight = UIColor(red: 1, green: 0.43, blue: 0.36, alpha: 1)
        let white = UIColor(white: 0.97, alpha: 1)
        if let time = rows.clock {
            clockText(main: time.main, fraction: time.fraction, centerY: rows.remaining == nil ? h / 2 : h * 0.31,
                      available: w * 0.94, scale: settings.textScale, foreground: white, accent: settings.theme.uiColor)
        }
        if let value = rows.remaining {
            let single = rows.clock == nil
            clockText(main: value.main, fraction: value.fraction, centerY: single ? h / 2 : h * 0.73,
                      available: single ? w * 0.94 : w * 0.68, scale: settings.textScale,
                      foreground: value.urgent ? highlight : (single ? white : settings.theme.uiColor),
                      accent: value.urgent ? .white : settings.theme.uiColor)
        }
    }
    private func clockText(main: String, fraction: String, centerY: CGFloat, available: CGFloat,
                           scale: Double, foreground: UIColor, accent: UIColor) {
        var size = CGFloat(height) * 0.49
        func make(_ value: String, _ size: CGFloat, _ color: UIColor) -> NSAttributedString {
            NSAttributedString(string: value, attributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold), .foregroundColor: color])
        }
        let natural = make(main, size, foreground).size().width + make(fraction, size * 0.68, accent).size().width + 5
        size *= min(1, available / natural) * min(1, CGFloat(scale) / 1.12)
        let a = make(main, size, foreground), b = make(fraction, size * 0.68, accent)
        let x = (CGFloat(width) - a.size().width - b.size().width - 5) / 2
        let top = centerY - a.size().height / 2
        a.draw(at: CGPoint(x: x, y: top))
        b.draw(at: CGPoint(x: x + a.size().width + 5, y: top + (a.size().height - b.size().height) * 0.78))
    }
}
