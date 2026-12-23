import XCTest
import AVFoundation
@testable import MyClockPiP

final class RendererTests: XCTestCase {
    private func reading(_ epoch: Double) -> ClockReading {
        PreciseClock().reading(network: false, system: epoch)
    }
    func testAllLayoutsProduceCorrectPixelDimensions() throws {
        for layout in ClockLayout.allCases {
            let renderer = try FrameRenderer(layout: layout)
            var settings = ClockSettings(); settings.layout = layout
            let frame = try XCTUnwrap(renderer.makeFrame(settings: settings, reading: reading(1_800_000_000)))
            let image = try XCTUnwrap(CMSampleBufferGetImageBuffer(frame))
            XCTAssertEqual(CVPixelBufferGetWidth(image), layout.width)
            XCTAssertEqual(CVPixelBufferGetHeight(image), layout.height)
            XCTAssertTrue(CMSampleBufferIsValid(frame))
        }
    }
    private func fingerprint(_ sample: CMSampleBuffer) throws -> UInt64 {
        let image = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(image)).assumingMemoryBound(to: UInt8.self)
        let count = CVPixelBufferGetBytesPerRow(image) * CVPixelBufferGetHeight(image)
        return stride(from: 0, to: count, by: 17).reduce(UInt64(0)) { ($0 &* 31) &+ UInt64(bytes[$1]) }
    }
    func testMillisecondsActuallyChangeRenderedPixels() throws {
        let renderer = try FrameRenderer(layout: .strip)
        var settings = ClockSettings()
        settings.target = Date(timeIntervalSince1970: 1_800_000_001)
        let a = try XCTUnwrap(renderer.makeFrame(settings: settings, reading: reading(1_800_000_000.123)))
        let b = try XCTUnwrap(renderer.makeFrame(settings: settings, reading: reading(1_800_000_000.789)))
        XCTAssertNotEqual(try fingerprint(a), try fingerprint(b))
    }
    func testCountdownStaysAtZeroAfterTarget() throws {
        let renderer = try FrameRenderer(layout: .strip)
        var settings = ClockSettings()
        settings.mode = .countdown
        settings.target = Date(timeIntervalSince1970: 1_800_000_000)
        let a = try XCTUnwrap(renderer.makeFrame(settings: settings, reading: reading(1_800_000_000)))
        let b = try XCTUnwrap(renderer.makeFrame(settings: settings, reading: reading(1_800_000_900)))
        XCTAssertEqual(try fingerprint(a), try fingerprint(b))
        let live = try XCTUnwrap(renderer.makeFrame(settings: settings, reading: reading(1_799_999_999)))
        XCTAssertNotEqual(try fingerprint(a), try fingerprint(live))
    }
    func testCompactSizesMatchTheFrameAspect() {
        XCTAssertEqual(ClockLayout.strip.aspectRatio, 2)
        XCTAssertEqual(ClockLayout.card.aspectRatio, 1.6, accuracy: 0.001)
    }
    func testLegacySettingsAndDisplayModes() throws {
        var settings = ClockSettings()
        settings.offsetMilliseconds = 123
        let legacy = try JSONEncoder().encode(settings)
        var decoded = try JSONDecoder().decode(ClockSettings.self, from: legacy)
        XCTAssertEqual(decoded.mode, .clock)
        XCTAssertEqual(decoded.offsetMilliseconds, 123)
        XCTAssertEqual(decoded.target, settings.target)
        let renderer = try FrameRenderer(layout: .strip)
        var images = Set<UInt64>()
        for mode in ClockDisplayMode.allCases {
            decoded.mode = mode
            let data = try JSONEncoder().encode(decoded)
            XCTAssertEqual(try JSONDecoder().decode(ClockSettings.self, from: data).mode, mode)
            let frame = try XCTUnwrap(renderer.makeFrame(settings: decoded, reading: reading(1_800_000_000)))
            images.insert(try fingerprint(frame))
        }
        XCTAssertEqual(images.count, 3)
    }
    func testCountdownAndEveryThemeRender() throws {
        let renderer = try FrameRenderer(layout: .strip)
        for theme in ClockTheme.allCases {
            for delta in [-10.0, 0, 0.001, 3, 3600] {
                try autoreleasepool {
                    var settings = ClockSettings(); settings.theme = theme; settings.mode = .countdown
                    settings.target = Date(timeIntervalSince1970: 1_800_000_000 + delta)
                    XCTAssertNotNil(try renderer.makeFrame(settings: settings, reading: reading(1_800_000_000)))
                }
            }
        }
    }
    func testPoolBackpressureIsBounded() throws {
        let renderer = try FrameRenderer(layout: .strip)
        var held: [CMSampleBuffer] = []
        for _ in 0..<6 {
            held.append(try XCTUnwrap(renderer.makeFrame(settings: ClockSettings(), reading: reading(10))))
        }
        XCTAssertNil(try renderer.makeFrame(settings: ClockSettings(), reading: reading(11)))
        XCTAssertEqual(held.count, 6)
    }
}
