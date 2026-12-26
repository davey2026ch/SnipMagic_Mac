import Foundation
import CoreGraphics
import CoreVideo

// MARK: - Pixel buffer

/// BGRA8 (premultiplied) pixel buffer. Memory row 0 is the TOP row of the image,
/// which matches CGImage's provider layout, so buffers can be stitched vertically
/// without any flipping.
struct PixelBuffer {
    static let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    let width: Int
    let bytes: [UInt8]

    /// Ignore thin scroll indicators when aligning, while preserving every
    /// original pixel in the result. Narrow regions need the full width.
    var alignmentInset: Int { width >= 160 ? min(24, width / 40) : 0 }

    var height: Int { width > 0 ? bytes.count / (width * 4) : 0 }
    var rowBytes: Int { width * 4 }

    init(width: Int, bytes: [UInt8]) {
        self.width = width
        self.bytes = bytes
    }

    init?(image: CGImage) {
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: raw.baseAddress, width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space, bitmapInfo: Self.bitmapInfo) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        self.init(width: w, bytes: bytes)
    }

    /// Copy only the selected pixels. Never retain a surface from the stream pool.
    init?(sample: CVPixelBuffer, width: Int, height: Int) {
        guard CVPixelBufferGetPixelFormatType(sample) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(sample) >= width, CVPixelBufferGetHeight(sample) >= height,
              CVPixelBufferLockBaseAddress(sample, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(sample, .readOnly) }
        guard let source = CVPixelBufferGetBaseAddress(sample) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(sample)
        let length = width * 4
        let pixels = [UInt8](unsafeUninitializedCapacity: length * height) { dst, count in
            for row in 0..<height {
                memcpy(dst.baseAddress! + row * length, source + row * stride, length)
            }
            count = length * height
        }
        self.init(width: width, bytes: pixels)
    }
}

// MARK: - Frame data

/// A captured frame plus precomputed row signatures used for fast scroll detection.
/// Each row is summarized into `segments` mean brightness values; two rows "match" when all
/// segment means are within a tolerance — fuzzy enough to absorb anti-aliasing noise.
struct FrameData {
    static let segments = 16

    let buffer: PixelBuffer
    /// segments × height mean brightness values (Int32), row-major.
    let signatures: [Int32]
    /// A row is "distinctive" when its segments differ enough to be useful for
    /// alignment (uniform backgrounds alone carry no displacement information).
    let distinctive: [Bool]
    var height: Int { buffer.height }
    var width: Int { buffer.width }

    init(buffer: PixelBuffer) {
        self.buffer = buffer
        let samplesPerSegment = min(16, max(1, buffer.width / Self.segments))
        let samples = samplesPerSegment * Self.segments
        let inset = buffer.alignmentInset
        let span = buffer.width - 2 * inset
        let columns = (0..<samples).map { (inset + $0 * span / samples) * 4 }
        var sigs = [Int32](repeating: 0, count: buffer.height * Self.segments)
        var dist = [Bool](repeating: false, count: buffer.height)

        for r in 0..<buffer.height {
            let start = r * buffer.rowBytes
            var low: Int32 = .max, high: Int32 = .min
            for segment in 0..<Self.segments {
                var sum: Int32 = 0
                for i in 0..<samplesPerSegment {
                    let idx = start + columns[segment * samplesPerSegment + i]
                    let b = Int32(buffer.bytes[idx]), g = Int32(buffer.bytes[idx + 1])
                    let red = Int32(buffer.bytes[idx + 2])
                    sum += b + g * 6 + red * 3
                }
                let value = sum / Int32(10 * samplesPerSegment)
                sigs[r * Self.segments + segment] = value
                low = min(low, value)
                high = max(high, value)
            }
            // Horizontal dividers and full-width stripes can have no contrast
            // within a row, yet still carry a strong vertical transition.
            let index = r * Self.segments
            dist[r] = high - low >= 12 || (r > 0 && abs(sigs[index] - sigs[index - Self.segments]) >= 4)
        }
        signatures = sigs
        distinctive = dist
    }
}

// MARK: - Scroll detector

enum ScrollDetectionResult {
    case noChange
    /// dy > 0: content scrolled up (new content at the bottom).
    /// topSticky / bottomSticky: leading/trailing rows that did NOT move
    /// (fixed page header / footer bands).
    case scrolled(dy: Int, topSticky: Int, bottomSticky: Int)
    /// No confident alignment found (fast fling, scene change, animation…).
    case unknown
}

enum ScrollDetector {
    static let minOverlap = 40
    static let rowSampleCount = 80
    static let pixelTolerance = 14
    static let verifyThreshold = 0.88
    static let maxVerifyCandidates = 24

    static func detect(anchor: FrameData, frame: FrameData) -> ScrollDetectionResult {
        let H = anchor.height
        guard frame.height == H, frame.width == anchor.width else { return .unknown }
        if anchor.buffer.bytes == frame.buffer.bytes { return .noChange }

        let top = stickyBand(anchor: anchor, frame: frame, height: H, fromTop: true)
        let bottom = stickyBand(anchor: anchor, frame: frame, height: H, fromTop: false)
        let contentHeight = H - top - bottom
        let required = min(minOverlap, max(8, contentHeight / 3))
        guard contentHeight >= required else { return .noChange }

        // Score the actual overlap. Trimming another 10% off the edges loses
        // precisely the rows needed when the user scrolls almost a page.
        func score(_ dy: Int, dense: Bool = false) -> Double? {
            let lo = top + max(0, -dy)
            let hi = H - bottom - max(0, dy)
            let step = dense ? 1 : max(1, (hi - lo) / rowSampleCount)
            var total = 0, matched = 0, error = 0
            for r in stride(from: lo, to: hi, by: step) {
                let old = r + dy
                // Text against whitespace is evidence AGAINST this offset.
                guard frame.distinctive[r] || anchor.distinctive[old] else { continue }
                total += 1
                var worst = 0
                for s in 0..<FrameData.segments {
                    let a = anchor.signatures[old * FrameData.segments + s]
                    let b = frame.signatures[r * FrameData.segments + s]
                    worst = max(worst, abs(Int(a - b)))
                    if worst > pixelTolerance { break }
                }
                if worst <= pixelTolerance {
                    matched += 1
                    error += worst
                }
            }
            guard total >= 4, matched * 5 >= total * 4 else { return nil }
            return (Double(matched) - Double(error) / 32) / Double(total)
        }

        func verified(_ dy: Int) -> Bool {
            verifyPixels(anchor: anchor, frame: frame, dy: dy, height: H,
                         topSticky: top, bottomSticky: bottom)
        }

        // Check short displacements first, including single-pixel scrolls.
        // Only an exact signature match can short-circuit the full search.
        var candidates: [(dy: Int, score: Double)] = []
        for distance in 0...(contentHeight - required) {
            for dy in [distance, -distance] {
                if let sampled = score(dy) {
                    // A repeated list can line up exactly at the sampling stride
                    // while unique labels between the sampled rows have moved.
                    let needsCheck = sampled == 1 && contentHeight - distance >= rowSampleCount * 2
                    let confidence = needsCheck ? (score(dy, dense: true) ?? 0) : sampled
                    if confidence == 1 {
                        if verified(dy) {
                            return dy == 0 ? .noChange : .scrolled(dy: dy, topSticky: top, bottomSticky: bottom)
                        }
                    } else if confidence > 0 {
                        candidates.append((dy, confidence))
                    }
                }
                if distance == 0 { break }
            }
        }
        candidates.sort {
            $0.score != $1.score ? $0.score > $1.score : abs($0.dy) < abs($1.dy)
        }
        for candidate in candidates.prefix(maxVerifyCandidates) where verified(candidate.dy) {
            return candidate.dy == 0 ? .noChange : .scrolled(dy: candidate.dy, topSticky: top, bottomSticky: bottom)
        }
        return .unknown
    }

    /// Are two frames essentially the same image (used to avoid fake "gaps"
    /// when the page is static or merely animating a tiny area)?
    static func framesSimilar(_ a: FrameData, _ b: FrameData) -> Bool {
        guard a.width == b.width, a.height == b.height else { return false }
        let H = a.height
        let W = a.width
        guard H > 0, W > 0 else { return true }
        let rowStep = max(1, H / 24)
        let colStep = max(1, W / 24)
        var equal = 0
        var total = 0
        var r = 0
        while r < H {
            var c = 0
            while c < W {
                let ia = (r * W + c) * 4
                let ib = (r * W + c) * 4
                let d = abs(Int(a.buffer.bytes[ia]) - Int(b.buffer.bytes[ib]))
                    + abs(Int(a.buffer.bytes[ia + 1]) - Int(b.buffer.bytes[ib + 1]))
                    + abs(Int(a.buffer.bytes[ia + 2]) - Int(b.buffer.bytes[ib + 2]))
                if d <= pixelTolerance { equal += 1 }
                total += 1
                c += colStep
            }
            r += rowStep
        }
        guard total > 0 else { return true }
        return Double(equal) / Double(total) >= 0.90
    }

    // MARK: Private

    private static func verifyPixels(anchor: FrameData, frame: FrameData, dy: Int, height H: Int,
                                     topSticky: Int, bottomSticky: Int) -> Bool {
        // Only rows that are content in BOTH frames (sticky bands excluded —
        // they match at dy = 0 and would let wrong offsets pass).
        let contentHi = H - bottomSticky
        let lo = max(0, -dy, topSticky, topSticky - dy)
        let hi = min(H, H - dy, contentHi, contentHi - dy)
        guard hi - lo >= 8 else { return false }
        let W = min(anchor.width, frame.width)
        let rowStep = max(1, (hi - lo) / 24)
        let inset = frame.buffer.alignmentInset
        let colStep = max(1, (W - 2 * inset) / 32)
        var pass = 0
        var total = 0
        var r = lo
        while r < hi {
            var c = inset
            while c < W - inset {
                let ia = ((r + dy) * W + c) * 4
                let ib = (r * W + c) * 4
                let dr = abs(Int(anchor.buffer.bytes[ia]) - Int(frame.buffer.bytes[ib]))
                let dg = abs(Int(anchor.buffer.bytes[ia + 1]) - Int(frame.buffer.bytes[ib + 1]))
                let db = abs(Int(anchor.buffer.bytes[ia + 2]) - Int(frame.buffer.bytes[ib + 2]))
                if dr <= pixelTolerance && dg <= pixelTolerance && db <= pixelTolerance { pass += 1 }
                total += 1
                c += colStep
            }
            r += rowStep
        }
        guard total > 0 else { return false }
        return Double(pass) / Double(total) >= verifyThreshold
    }

    /// Longest run of identical leading (or trailing) rows between the two frames.
    /// Only meaningful when the rest of the content has moved (dy ≠ 0).
    /// Bands made of uniform rows (blank page areas) are rejected — they look
    /// "sticky" between any two frames; a real fixed header/footer has structure.
    private static func stickyBand(anchor: FrameData, frame: FrameData, height H: Int, fromTop: Bool) -> Int {
        let W = min(anchor.width, frame.width)
        let inset = frame.buffer.alignmentInset
        let colStep = max(1, (W - 2 * inset) / 64)
        let maxBand = H / 3
        var count = 0
        var distinctiveRows = 0
        for i in 0..<maxBand {
            let r = fromTop ? i : H - 1 - i
            var equal = 0
            var total = 0
            var c = inset
            while c < W - inset {
                let ia = (r * W + c) * 4
                let ib = (r * W + c) * 4
                let d = abs(Int(anchor.buffer.bytes[ia]) - Int(frame.buffer.bytes[ib]))
                    + abs(Int(anchor.buffer.bytes[ia + 1]) - Int(frame.buffer.bytes[ib + 1]))
                    + abs(Int(anchor.buffer.bytes[ia + 2]) - Int(frame.buffer.bytes[ib + 2]))
                if d <= pixelTolerance { equal += 1 }
                total += 1
                c += colStep
            }
            guard total > 0, Double(equal) / Double(total) >= 0.95 else { break }
            if frame.distinctive[r] && anchor.distinctive[r] {
                // A few partially sampled glyphs at a margin aren't a fixed bar.
                let base = r * FrameData.segments
                let matches = (base..<(base + FrameData.segments)).allSatisfy {
                    abs(anchor.signatures[$0] - frame.signatures[$0]) <= 3
                }
                guard matches else { break }
                distinctiveRows += 1
            }
            count += 1
        }
        guard count >= 8, distinctiveRows >= 3 else { return 0 }
        return count
    }
}

// MARK: - Stitch builder

/// Accumulates frames of a fixed-size viewport into one tall image.
///
/// Bookkeeping model: every frame row r (outside sticky bands) maps to a
/// "document" coordinate `docOffset + r`. `docOffset` advances by the detected
/// scroll dy each frame, which gives correct de-dup when the user scrolls up
/// and back down. The canvas covers a document range ending at `accEnd`.
final class LongScreenshotBuilder {
    enum Event {
        case started
        case appended(Int)   // rows appended
        case noChange
        case scrolledUp
        case gap             // discontinuity; rows appended after a separator
        case skipped         // no reliable alignment yet
        case capped          // max height reached → caller should finish
    }

    static let separatorRows = 8

    let width: Int
    let maxRows: Int

    private let canvas: NSMutableData
    private(set) var accEnd = 0          // document coordinate of canvas bottom
    private(set) var docOffset = 0       // document coordinate of current frame row 0
    private var anchor: FrameData?
    private var pendingGap: FrameData?
    private var lastGapTime: CFTimeInterval = -10
    private(set) var stickyTop = 0
    private(set) var stickyBottom = 0
    private(set) var gapCount = 0
    private(set) var capped = false

    private static let gapCooldown: CFTimeInterval = 1.5

    /// Seam refinement: pixel-exact re-alignment of the append position against
    /// the canvas tail. Absorbs any drift from ambiguous dy detection (regions
    /// with runs of identical rows) so seams never slip, frame after frame.
    private static let seamSearchRadius = 12
    private static let seamContextRows = 24
    private static let seamMaxAvgDiff = 48.0

    private var finished = false

    var canvasRows: Int {
        let rb = width * 4
        return rb > 0 ? canvas.length / rb : 0
    }

    init(width: Int) {
        self.width = max(1, width)
        self.canvas = NSMutableData()
        // Cap total memory around 320 MB.
        self.maxRows = max(600, min(30_000, 320_000_000 / (self.width * 4)))
    }

    // MARK: Processing

    func process(frame: FrameData, at time: CFTimeInterval) -> Event {
        guard !finished, frame.width == width, frame.height > 0 else { return .skipped }
        guard !capped else { return .capped }
        guard let previous = anchor else {
            appendRows(frame, from: 0, to: frame.height)
            accEnd = canvasRows
            anchor = frame
            return capped ? .capped : .started
        }
        guard previous.height == frame.height else { return .skipped }

        var result = ScrollDetector.detect(anchor: previous, frame: frame)
        let gapsBefore = gapCount
        if case .unknown = result {
            // A single animated, torn or partially loaded frame must not change
            // the document coordinates. Try the trusted anchor again next time.
            if ScrollDetector.framesSimilar(previous, frame) {
                pendingGap = nil
                return .noChange
            }
            guard let pending = pendingGap else {
                pendingGap = frame
                return .skipped
            }
            result = ScrollDetector.detect(anchor: pending, frame: frame)
            if case .unknown = result {
                pendingGap = frame
                return .skipped
            }
            // A stable new scene or two mutually aligned frames confirm a jump.
            // Retain the first frame after the gap, including its unique rows.
            if case .noChange = result, time - lastGapTime < Self.gapCooldown {
                pendingGap = frame
                return .skipped
            }
            appendGap(pending, at: time)
            if capped { return .capped }
        }
        pendingGap = nil
        let event: Event
        switch result {
        case .noChange:
            event = .noChange
        case .scrolled(let dy, let top, let bottom):
            docOffset += dy
            anchor = frame
            if dy < 0 {
                event = .scrolledUp
            } else {
                event = extendCanvas(frame, top: top, bottom: bottom, at: time)
            }
        case .unknown:
            return .skipped
        }
        if capped { return .capped }
        return gapCount > gapsBefore ? .gap : event
    }

    private func appendGap(_ frame: FrameData, at time: CFTimeInterval) {
        appendSeparator()
        guard !capped else { return }
        docOffset = accEnd - stickyTop
        let end = frame.height - stickyBottom
        appendRows(frame, from: stickyTop, to: end)
        accEnd = docOffset + end
        anchor = frame
        gapCount += 1
        lastGapTime = time
    }

    private func extendCanvas(_ frame: FrameData, top: Int, bottom: Int, at time: CFTimeInterval) -> Event {
        stickyTop = max(stickyTop, top)
        // Only the original viewport includes a footer. Never trim it twice
        // when whitespace above the footer happens to match on a later frame.
        if stickyBottom == 0, bottom > 0, footerMatches(frame, band: bottom) {
            canvas.length -= bottom * width * 4
            accEnd -= bottom
            stickyBottom = bottom
        }

        let end = frame.height - stickyBottom
        let estimate = accEnd - docOffset
        guard estimate >= stickyTop else {
            appendGap(frame, at: time)
            return .gap
        }
        guard estimate < end else { return .noChange }
        let start = refineSeam(frame, estimate: estimate, end: end)
        docOffset = accEnd - start
        appendRows(frame, from: start, to: end)
        accEnd = docOffset + end
        return .appended(end - start)
    }

    /// Freeze the canvas before handing its data provider to the editor.
    func finish() -> CGImage? {
        if !finished, let frame = anchor, stickyBottom > 0 {
            appendRows(frame, from: frame.height - stickyBottom, to: frame.height)
        }
        finished = true
        pendingGap = nil
        return makeImage()
    }

    private func makeImage() -> CGImage? {
        let h = canvasRows
        guard h > 0 else { return nil }
        guard let provider = CGDataProvider(data: canvas as CFData) else { return nil }
        return CGImage(
            width: width,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: PixelBuffer.bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    /// Small preview image. Rendered immediately (on the caller's queue) so the
    /// returned image owns its bytes and later canvas mutations are safe.
    func makePreviewImage(maxPixelWidth: Int) -> CGImage? {
        let w = width
        let h = canvasRows
        guard w > 0, h > 0 else { return nil }
        let scale = min(1, Double(maxPixelWidth) / Double(w), 1040 / Double(h))
        let targetW = max(1, Int(Double(w) * scale))
        let targetH = max(1, Int(Double(h) * scale))
        // Sample into a small independent bitmap. Creating a CGImage backed
        // by the growing NSMutableData for every preview can copy the full canvas.
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: targetW, height: targetH, bitsPerComponent: 8,
                                  bytesPerRow: targetW * 4, space: space, bitmapInfo: PixelBuffer.bitmapInfo),
              let dest = ctx.data else { return nil }
        let columns = (0..<targetW).map { $0 * w / targetW }
        for y in 0..<targetH {
            let source = canvas.bytes.advanced(by: (y * h / targetH) * w * 4)
            let row = dest.advanced(by: y * targetW * 4)
            for x in 0..<targetW {
                let pixel = source.load(fromByteOffset: columns[x] * 4, as: UInt32.self)
                row.storeBytes(of: pixel, toByteOffset: x * 4, as: UInt32.self)
            }
        }
        return ctx.makeImage()
    }

    // MARK: Private

    private func appendRows(_ frame: FrameData, from: Int, to: Int) {
        guard from < to, from >= 0 else { return }
        let rowBytes = width * 4
        let start = from * rowBytes
        let rows = min(to - from, maxRows - canvasRows)
        if rows + canvasRows >= maxRows { capped = true }
        guard rows > 0 else { return }
        let count = rows * rowBytes
        frame.buffer.bytes.withUnsafeBytes { raw in
            canvas.append(raw.baseAddress!.advanced(by: start), length: count)
        }
    }

    private func appendSeparator() {
        guard canvasRows + Self.separatorRows < maxRows else {
            capped = true
            return
        }
        let rowBytes = width * 4
        var row = [UInt8](repeating: 255, count: rowBytes)
        let half = LongScreenshotBuilder.separatorRows / 2
        for _ in 0..<half {
            canvas.append(&row, length: rowBytes) // white
        }
        for i in 0..<rowBytes {
            row[i] = (i % 4 == 3) ? 255 : 225    // light gray, opaque
        }
        for _ in 0..<(LongScreenshotBuilder.separatorRows - half) {
            canvas.append(&row, length: rowBytes)
        }
    }

    /// Find the frame row that pixel-exactly continues the canvas tail, searching
    /// around the bookkeeping estimate. Returns the estimate unchanged when no
    /// candidate correlates well (e.g. the content genuinely changed).
    private func refineSeam(_ frame: FrameData, estimate s: Int, end e: Int) -> Int {
        let N = min(LongScreenshotBuilder.seamContextRows, canvasRows)
        guard N >= 12, frame.height > 0 else { return s }
        let inset = frame.buffer.alignmentInset
        let colStep = max(1, (width - 2 * inset) / 64)
        let rows = canvasRows
        let canvasBytes = UnsafeRawPointer(canvas.bytes)
        let frameBytes = frame.buffer.bytes
        let frameH = frame.height

        let lo = max(stickyTop + N, s - LongScreenshotBuilder.seamSearchRadius)
        let hi = min(e, s + LongScreenshotBuilder.seamSearchRadius)
        guard lo <= hi else { return s }

        var bestS = s
        var bestScore = Int64.max
        for cand in lo...hi {
            guard cand - N >= 0, cand <= frameH else { continue }
            var score: Int64 = 0
            var count = 0
            for i in 0..<N {
                let cr = (rows - N + i) * width * 4
                let fr = (cand - N + i) * width * 4
                var c = inset
                while c < width - inset {
                    let cc = cr + c * 4
                    let ff = fr + c * 4
                    score &+= Int64(abs(Int(canvasBytes.load(fromByteOffset: cc, as: UInt8.self)) - Int(frameBytes[ff])))
                    score &+= Int64(abs(Int(canvasBytes.load(fromByteOffset: cc + 1, as: UInt8.self)) - Int(frameBytes[ff + 1])))
                    score &+= Int64(abs(Int(canvasBytes.load(fromByteOffset: cc + 2, as: UInt8.self)) - Int(frameBytes[ff + 2])))
                    count += 3
                    c += colStep
                }
            }
            guard count > 0 else { continue }
            let avg = Double(score) / Double(count)
            // Blank or periodic tails may tie across the whole search range.
            // Prefer the measured displacement, never the earliest matching row.
            if avg < LongScreenshotBuilder.seamMaxAvgDiff,
               score < bestScore || (score == bestScore && abs(cand - s) < abs(bestS - s)) {
                bestScore = score
                bestS = cand
            }
        }
        return bestS
    }

    /// Does the bottom `band` rows of the canvas match the frame's fixed footer?
    private func footerMatches(_ frame: FrameData, band: Int) -> Bool {
        let rows = canvasRows
        guard rows >= band, frame.height >= band else { return false }
        let W = width
        let frameH = frame.height
        let colStep = max(1, W / 64)
        var equal = 0
        var total = 0
        let canvasBytes = UnsafeRawPointer(canvas.bytes)
        for i in 0..<band {
            let canvasRow = rows - band + i
            let frameRow = frameH - band + i
            var c = 0
            while c < W {
                let ic = canvasRow * W * 4 + c * 4
                let ifr = frameRow * W * 4 + c * 4
                let d = abs(Int(canvasBytes.load(fromByteOffset: ic, as: UInt8.self)) - Int(frame.buffer.bytes[ifr]))
                    + abs(Int(canvasBytes.load(fromByteOffset: ic + 1, as: UInt8.self)) - Int(frame.buffer.bytes[ifr + 1]))
                    + abs(Int(canvasBytes.load(fromByteOffset: ic + 2, as: UInt8.self)) - Int(frame.buffer.bytes[ifr + 2]))
                if d <= ScrollDetector.pixelTolerance { equal += 1 }
                total += 1
                c += colStep
            }
        }
        guard total > 0 else { return false }
        return Double(equal) / Double(total) >= 0.90
    }
}
