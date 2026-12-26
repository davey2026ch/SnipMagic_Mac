import CoreGraphics
import CoreVideo
import Foundation
import Testing
@testable import ScreenshotTool

struct LongCaptureTests {
    private let width = 256
    private let height = 240

    // Each document row has a stable, non-periodic pattern. Compare the entire
    // result so that a missing strip and a duplicate cannot cancel each other.
    private func pixels(_ rows: Range<Int>, blank: Range<Int> = 0..<0, sparse: Bool = false) -> [UInt8] {
        var bytes = [UInt8]()
        bytes.reserveCapacity(rows.count * width * 4)
        for y in rows {
            var seed = UInt32(truncatingIfNeeded: y) &* 2654435761
            for x in 0..<width {
                if x % 16 == 0 { seed = seed &* 1664525 &+ 1013904223 }
                let value: UInt8 = blank.contains(y) || (sparse && (y % 36 >= 7 || x > 160))
                    ? 255 : UInt8(seed >> 24)
                bytes.append(contentsOf: [value, value, value, 255])
            }
        }
        return bytes
    }

    private func frame(_ offset: Int, blank: Range<Int> = 0..<0, sparse: Bool = false,
                       header: Int = 0, footer: Int = 0) -> FrameData {
        let body = pixels((offset + header)..<(offset + height - footer), blank: blank, sparse: sparse)
        let bytes = pixels(-header..<0) + body + pixels(-100..<(footer - 100))
        return FrameData(buffer: PixelBuffer(width: width, bytes: bytes))
    }

    private func check(_ builder: LongScreenshotBuilder, expected: [UInt8]) throws {
        let image = try #require(builder.finish())
        #expect(image.height == expected.count / (4 * width))
        let data = try #require(image.dataProvider?.data)
        let actual = UnsafeBufferPointer(start: CFDataGetBytePtr(data), count: CFDataGetLength(data))
        let matches = actual.elementsEqual(expected)
        #expect(matches)
        #expect(builder.gapCount == 0)
    }

    @Test func pausesMicroScrollAndBacktracking() throws {
        let builder = LongScreenshotBuilder(width: width)
        for (i, offset) in [0, 0, 1, 2, 4, 7, 7, 125, 65, 124, 125, 136, 136].enumerated() {
            _ = builder.process(frame: frame(offset), at: Double(i) * 0.05)
        }
        try check(builder, expected: pixels(0..<(height + 136)))
    }

    @Test func repeatedTextDuringInertialScroll() throws {
        let builder = LongScreenshotBuilder(width: width)
        var offset = 0
        for i in 0..<80 {
            offset += i == 0 ? 0 : (i * 53) % 153
            _ = builder.process(frame: frame(offset, sparse: true), at: Double(i) / 30)
        }
        try check(builder, expected: pixels(0..<(height + offset), sparse: true))
    }

    @Test func movingScrollIndicatorDoesNotBreakOverlap() throws {
        let builder = LongScreenshotBuilder(width: width)
        let bodyBytes = (width - 6) * 4
        for (i, offset) in [0, 45, 111, 211, 243].enumerated() {
            var bytes = pixels(offset..<(height + offset))
            for y in (i * 28)..<(i * 28 + 85) {
                for x in (width - 6)..<width {
                    let index = (y * width + x) * 4
                    bytes[index] = 0
                    bytes[index + 1] = 0
                    bytes[index + 2] = 0
                }
            }
            _ = builder.process(frame: FrameData(buffer: PixelBuffer(width: width, bytes: bytes)), at: Double(i) / 30)
        }
        let image = try #require(builder.finish())
        #expect(image.width == width)
        try #require(image.height == height + 243)
        #expect(builder.gapCount == 0)
        let expected = pixels(0..<image.height)
        let data = try #require(image.dataProvider?.data)
        let actual = UnsafeBufferPointer(start: CFDataGetBytePtr(data), count: CFDataGetLength(data))
        let matches = (0..<image.height).allSatisfy { y in
            let start = y * width * 4
            let body = start..<(start + bodyBytes)
            return actual[body].elementsEqual(expected[body])
        }
        #expect(matches)
    }

    @Test func blankSeamDoesNotDuplicateRows() throws {
        let builder = LongScreenshotBuilder(width: width)
        let blank = 191..<259
        for offset in [0, 70, 130] {
            _ = builder.process(frame: frame(offset, blank: blank), at: Double(offset) / 100)
        }
        try check(builder, expected: pixels(0..<(height + 130), blank: blank))
    }

    @Test func sparseTextAndFastScroll() throws {
        let builder = LongScreenshotBuilder(width: width)
        for offset in [0, 26, 82, 272, 320] {
            _ = builder.process(frame: frame(offset, sparse: true), at: Double(offset) / 500)
        }
        try check(builder, expected: pixels(0..<(height + 320), sparse: true))
    }

    @Test func transientBadFrameDoesNotBreakAlignment() throws {
        let builder = LongScreenshotBuilder(width: width)
        for (i, offset) in [0, 55, 1600, 117, 144].enumerated() {
            _ = builder.process(frame: frame(offset), at: Double(i) / 24)
        }
        try check(builder, expected: pixels(0..<(height + 144)))
    }

    @Test func sustainedJumpRetainsFirstFrameAfterGap() {
        let builder = LongScreenshotBuilder(width: width)
        for (i, offset) in [0, 900, 915, 960, 960].enumerated() {
            _ = builder.process(frame: frame(offset), at: Double(i) / 24)
        }
        #expect(builder.gapCount == 1)
        #expect(builder.canvasRows == height * 2 + 60 + LongScreenshotBuilder.separatorRows)
    }

    @Test func fixedBarsAppearOnlyOnce() throws {
        let builder = LongScreenshotBuilder(width: width)
        for offset in [0, 34, 68, 41, 75, 112] {
            let next = frame(offset, header: 20, footer: 16)
            _ = builder.process(frame: next, at: Double(offset) / 100)
        }
        let image = try #require(builder.finish())
        let data = try #require(image.dataProvider?.data)
        let actual = UnsafeBufferPointer(start: CFDataGetBytePtr(data), count: CFDataGetLength(data))
        let expected = pixels(-20..<0) + pixels(20..<(height + 112 - 16)) + pixels(-100 ..< -84)
        let matches = actual.elementsEqual(expected)
        #expect(matches)
        #expect(builder.gapCount == 0)
    }

    @Test func fullWidthBandsAndDuplicateFrames() throws {
        let builder = LongScreenshotBuilder(width: width)
        var doc = pixels(0..<(height + 157))
        for row in 0..<(height + 157) {
            let value = doc[row * width * 4]
            for x in 0..<width {
                let index = (row * width + x) * 4
                doc[index] = value
                doc[index + 1] = value
                doc[index + 2] = value
            }
        }
        for offset in [0, 25, 25, 83, 157, 157] {
            let bytes = Array(doc[(offset * width * 4)..<((offset + height) * width * 4)])
            _ = builder.process(frame: FrameData(buffer: PixelBuffer(width: width, bytes: bytes)), at: 0)
        }
        try check(builder, expected: doc)
    }

    @Test func fixedBarsAndBlankEdgesDoNotGrowOnFinish() throws {
        let builder = LongScreenshotBuilder(width: width)
        for offset in [0, 70, 120] {
            let next = frame(offset, blank: 265..<350, header: 16, footer: 16)
            _ = builder.process(frame: next, at: 0)
        }
        let first = try #require(builder.finish())
        _ = builder.process(frame: frame(170), at: 1)
        let second = try #require(builder.finish())
        #expect(first.height == height + 120)
        #expect(second.height == first.height)
    }

    @Test func paddedBGRAAndColorOrder() throws {
        let rgba: [UInt8] = [255, 0, 0, 255, 0, 0, 255, 255]
        let provider = try #require(CGDataProvider(data: Data(rgba) as CFData))
        let image = try #require(CGImage(width: 1, height: 2, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let initial = try #require(PixelBuffer(image: image))
        let bgra: [UInt8] = [0, 0, 255, 255, 255, 0, 0, 255]
        #expect(initial.bytes == bgra)
        let sample = try makeSample(PixelBuffer(width: 1, bytes: bgra))
        let captured = try #require(PixelBuffer(sample: sample, width: 1, height: 2))
        #expect(captured.bytes == bgra)
        #expect(PixelBuffer(sample: sample, width: 2, height: 2) == nil)
    }

    private func makeSample(_ buffer: PixelBuffer) throws -> CVPixelBuffer {
        var value: CVPixelBuffer?
        let options = [kCVPixelBufferBytesPerRowAlignmentKey: 64] as CFDictionary
        let result = CVPixelBufferCreate(nil, buffer.width, buffer.height, kCVPixelFormatType_32BGRA, options, &value)
        try #require(result == kCVReturnSuccess)
        let sample = try #require(value)
        try #require(CVPixelBufferLockBaseAddress(sample, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(sample, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(sample))
        let stride = CVPixelBufferGetBytesPerRow(sample)
        buffer.bytes.withUnsafeBytes { src in
            for y in 0..<buffer.height {
                memcpy(base + stride * y, src.baseAddress! + y * buffer.rowBytes, buffer.rowBytes)
            }
        }
        return sample
    }

    @Test func streamDrainsInOrderAndIgnoresStaleSamples() async throws {
        let builder = LongScreenshotBuilder(width: width)
        _ = builder.process(frame: frame(0), at: 0)
        let initial = try #require(builder.finish())
        let output = LongCaptureOutput(initial: initial, wantsPreview: true, onProgress: { _ in }, onStop: {})
        let first = try makeSample(frame(80).buffer)
        let stale = try makeSample(frame(178).buffer)
        let final = try makeSample(frame(140).buffer)
        output.queue.sync {
            output.receive(first, at: 1)
            output.receive(stale, at: 1)
            output.receive(stale, at: 0.5)
            output.receive(first, at: 2)
        }
        let image = await withCheckedContinuation { continuation in
            output.finish(finalSample: final) { continuation.resume(returning: $0) }
        }
        output.queue.sync { output.receive(stale, at: 3) }
        let captured = try #require(image)
        let data = try #require(captured.dataProvider?.data)
        let actual = UnsafeBufferPointer(start: CFDataGetBytePtr(data), count: CFDataGetLength(data))
        let matches = actual.elementsEqual(pixels(0..<(height + 140)))
        #expect(matches)
    }
}
