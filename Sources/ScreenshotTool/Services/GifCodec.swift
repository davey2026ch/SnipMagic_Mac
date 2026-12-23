import CoreGraphics
import Foundation

/// GIF 编解码内核（不依赖任何 UI）。
///
/// 只做两件事：
/// 1. **量化**：BGRA → ≤256 色的索引像素 + 局部调色板；
/// 2. **写出**：GIF89a 文件（每帧整幅替换 + 局部调色板 + LZW）。
///
/// 为什么不用 ImageIO 直接写：ImageIO 每帧都要我们给一张 24 位图，它会自己重新量化，
/// 调色板与延迟都不受控（延迟还会被部分播放器钳到 100ms）。自己写可以精确控制
/// 每帧调色板与 centisecond 延迟，且播放页可以直接把索引像素画出来，省掉解压步骤。
///
/// 量化画质（2026-12-22 重做；12-23 二轮：去噪提清晰度）：
/// - 旧版只做中位切分、无抖动、按「色箱」硬切 → 照片/渐变上大片色块，脸发花（比截图糊得多）；
/// - 一轮：5 位直方图中位切分 → k-means 精修调色板 → 建**整张** 32768 项
///   「5 位 RGB → 最近调色板色」查找表（SIMD）→ 蛇形误差扩散抖动；
/// - 二轮：录制抓帧先做**轻度亮度锐化**（补偿抖动带来的发虚），抖动改成 **Atkinson**（只扩散 6/8 误差，
///   颗粒比 Floyd–Steinberg 少约三成、细节更立得住），k-means 迭代加到 4 轮；
/// - 录制走 `quantizeFrame`：上一帧调色板仍够用时沿用它，且**原始像素没变的像素直接沿用上一帧索引**，
///   静止区域不会因为调色板漂移 / 误差扩散把抖动图案重算一遍而乱闪。
enum GifCodec {

    /// 抖动强度（0 = 不抖动，1 = 满强度）。Atkinson 在 0.9 时色带已看不出来，颗粒又明显少于 FS。
    static let defaultDither: Double = 0.9
    /// 录制抓帧的轻度亮度锐化量（0 = 关）。只提亮度、RGB 同加，不产生彩边。
    static let defaultSharpen: Double = 0.5
    /// k-means 精修轮数（只在建调色板时跑；调色板沿用时不重复花时间）。
    private static let kmeansRefineIterations = 4

    // MARK: - 调色板上下文（可跨帧复用）

    /// 一帧使用的调色板 + 查找表 + 分量缓存。构建一次约 5–7ms（大头是 32768 项查找表），
    /// 录制时相似画面直接复用上一帧这个对象，连构建都省了。
    final class PaletteContext {
        let palette: [UInt32]
        let minCodeSize: Int
        fileprivate let lut: [UInt8]
        fileprivate let pr8: [Int]
        fileprivate let pg8: [Int]
        fileprivate let pb8: [Int]

        fileprivate init(palette: [UInt32], minCodeSize: Int, lut: [UInt8]) {
            self.palette = palette
            self.minCodeSize = minCodeSize
            self.lut = lut
            var r = [Int](repeating: 0, count: palette.count)
            var g = r, b = r
            for j in 0..<palette.count {
                let c = palette[j]
                r[j] = Int((c >> 16) & 255)
                g[j] = Int((c >> 8) & 255)
                b[j] = Int(c & 255)
            }
            self.pr8 = r
            self.pg8 = g
            self.pb8 = b
        }
    }

    // MARK: - 感知距离

    /// 感知距离（近似 redmean 的固定权重 2:4:3，够用且能直接放进 SIMD / 剪枝）。
    @inline(__always)
    private static func colorDist(_ r1: Int, _ g1: Int, _ b1: Int, _ r2: Int, _ g2: Int, _ b2: Int) -> Int {
        let dr = r1 - r2, dg = g1 - g2, db = b1 - b2
        return 2 * dr * dr + 4 * dg * dg + 3 * db * db
    }

    // MARK: - 量化

    /// 通用入口：一帧 BGRA → 索引像素 + 调色板（不带上一帧上下文）。
    /// `sharpen` 默认 0：输入若是已经量化/抖动过的画面（标注帧重新量化）不能再锐化，否则会放大噪点。
    static func quantize(bgra: [UInt8], width: Int, height: Int, maxColors: Int = 256,
                         dither: Double = defaultDither, sharpen: Double = 0)
        -> (indices: [UInt8], palette: [UInt32], minCodeSize: Int) {
        let frame = quantizeFrame(bgra: bgra, width: width, height: height,
                                  maxColors: maxColors, dither: dither, sharpen: sharpen)
        return (frame.indices, frame.context.palette, frame.context.minCodeSize)
    }

    /// 录制用：带上一帧上下文的量化。上一帧调色板对当前画面仍然够用就沿用，
    /// 并把「原始像素没变」的像素直接锁成上一帧的索引（静止区域零闪烁）。
    /// 录制抓到的原始画面默认先做轻度亮度锐化（`sharpen = 0.5`）。
    static func quantizeFrame(bgra: [UInt8], width: Int, height: Int,
                              previous: PaletteContext? = nil,
                              previousPixels: [UInt8]? = nil,
                              previousIndices: [UInt8]? = nil,
                              maxColors: Int = 256,
                              dither: Double = defaultDither,
                              sharpen: Double = defaultSharpen) -> (indices: [UInt8], context: PaletteContext) {
        let pixelCount = width * height
        guard pixelCount > 0, bgra.count >= pixelCount * 4 else {
            // 空输入：返回空调色板结果（调用方按「无帧」处理）
            let ctx = PaletteContext(palette: [0, 0, 0, 0], minCodeSize: 2,
                                     lut: [UInt8](repeating: 0, count: 32768))
            return ([], ctx)
        }

        // 锐化只喂给「量化/调色板」；和上一帧逐像素比对仍用原始像素，不然锚定会全部失效。
        let working = sharpen > 0 ? sharpenLuma(bgra, width: width, height: height, amount: sharpen) : bgra

        // 能否沿用上一帧调色板：改动不多，且改动处用旧调色板量化误差可接受。
        if let prev = previous, prev.palette.count <= 256,
           let prevPixels = previousPixels, prevPixels.count >= pixelCount * 4 {
            let fit = paletteFit(bgra: bgra, width: width, height: height, context: prev, previousPixels: prevPixels)
            if fit.reusable {
                let anchorIdx: [UInt8]? = (previousIndices?.count ?? 0) >= pixelCount ? previousIndices : nil
                let indices = mapPixels(raw: bgra, work: working, width: width, height: height, context: prev,
                                        anchorPixels: anchorIdx == nil ? nil : prevPixels,
                                        anchorIndices: anchorIdx,
                                        dither: dither)
                return (indices, prev)
            }
        }

        let ctx = makeContext(bgra: working, width: width, height: height, maxColors: maxColors)
        let indices = mapPixels(raw: bgra, work: working, width: width, height: height, context: ctx,
                                anchorPixels: nil, anchorIndices: nil, dither: dither)
        return (indices, ctx)
    }

    /// CGImage → 量化（动图页签上叠了标注的帧要重新量化时用）。
    /// 渲染到 BGRA 缓冲后复用上面那条快路径。
    static func quantize(image: CGImage, width: Int, height: Int, maxColors: Int = 256,
                         dither: Double = defaultDither)
        -> (indices: [UInt8], palette: [UInt32], minCodeSize: Int)? {
        guard width > 0, height > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ok: Bool = bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        return quantize(bgra: bytes, width: width, height: height, maxColors: maxColors, dither: dither)
    }

    // MARK: - 沿用上一帧调色板的判定

    /// 抽样统计：当前帧和上一帧相比改了多少、改动处用旧调色板量化误差多大。
    struct PaletteFit {
        /// 抽样点里源像素发生变化的占比（0…1）
        var changedFraction: Double
        /// 改动像素的平均误差（|ΔR|+|ΔG|+|ΔB|，0…765）
        var meanError: Double
        /// 改动像素里误差明显偏大（> 96，即平均每通道 > 32）的占比（0…1）
        var badFraction: Double
        /// 上一帧调色板是否还够用：改动面积不大、改动处也没有旧调色板明显盖不住的颜色。
        /// 例：光标移动（白/灰/黑，误差通常 < 60）→ 沿用；新弹出红色徽标（误差 > 96）→ 重建。
        var reusable: Bool { changedFraction == 0 || (changedFraction <= 0.5 && meanError <= 110 && badFraction <= 0.25) }
    }

    /// 抽样约 4096 个点做判定（逐点全扫太贵；采样已经足够稳）。
    static func paletteFit(bgra: [UInt8], width: Int, height: Int,
                           context: PaletteContext, previousPixels: [UInt8]) -> PaletteFit {
        let pixelCount = width * height
        let samples = min(pixelCount, 4096)
        let step = max(1, pixelCount / samples)
        var changed = 0
        var bad = 0
        var errSum = 0
        var sampled = 0
        bgra.withUnsafeBufferPointer { cur in
            previousPixels.withUnsafeBufferPointer { prev in
                context.lut.withUnsafeBufferPointer { table in
                    context.palette.withUnsafeBufferPointer { pal in
                        var p = 0
                        while p < pixelCount {
                            sampled += 1
                            let o = p * 4
                            // 只比 RGB（屏幕抓帧 alpha 恒为 255，不必参与比较）
                            if cur[o] != prev[o] || cur[o + 1] != prev[o + 1] || cur[o + 2] != prev[o + 2] {
                                changed += 1
                                let b = Int(cur[o]) >> 3
                                let g = Int(cur[o + 1]) >> 3
                                let r = Int(cur[o + 2]) >> 3
                                let c = pal[Int(table[(r << 10) | (g << 5) | b])]
                                let d = abs(Int(cur[o + 2]) - Int((c >> 16) & 255))
                                    + abs(Int(cur[o + 1]) - Int((c >> 8) & 255))
                                    + abs(Int(cur[o]) - Int(c & 255))
                                errSum += d
                                if d > 96 { bad += 1 }
                            }
                            p += step
                        }
                    }
                }
            }
        }
        guard sampled > 0 else { return PaletteFit(changedFraction: 0, meanError: 0, badFraction: 0) }
        let changedFraction = Double(changed) / Double(sampled)
        let meanError = changed > 0 ? Double(errSum) / Double(changed) : 0
        let badFraction = changed > 0 ? Double(bad) / Double(changed) : 0
        return PaletteFit(changedFraction: changedFraction, meanError: meanError, badFraction: badFraction)
    }

    // MARK: - 建调色板

    /// 5 位直方图 → 中位切分 → k-means 精修 → 完整查找表。
    private static func makeContext(bgra: [UInt8], width: Int, height: Int, maxColors: Int) -> PaletteContext {
        let pixelCount = width * height
        let maxColors = max(2, min(256, maxColors))

        let bucketTotal = 32768
        var counts = [Int32](repeating: 0, count: bucketTotal)
        var sumR = [Int32](repeating: 0, count: bucketTotal)
        var sumG = [Int32](repeating: 0, count: bucketTotal)
        var sumB = [Int32](repeating: 0, count: bucketTotal)

        bgra.withUnsafeBufferPointer { buf in
            counts.withUnsafeMutableBufferPointer { c in
                sumR.withUnsafeMutableBufferPointer { sr in
                    sumG.withUnsafeMutableBufferPointer { sg in
                        sumB.withUnsafeMutableBufferPointer { sb in
                            var i = 0
                            for _ in 0..<pixelCount {
                                let b = Int(buf[i]) >> 3
                                let g = Int(buf[i + 1]) >> 3
                                let r = Int(buf[i + 2]) >> 3
                                let idx = (r << 10) | (g << 5) | b
                                c[idx] += 1
                                sr[idx] += Int32(buf[i + 2])
                                sg[idx] += Int32(buf[i + 1])
                                sb[idx] += Int32(buf[i])
                                i += 4
                            }
                        }
                    }
                }
            }
        }

        var nonEmpty: [Int] = []
        nonEmpty.reserveCapacity(1024)
        for i in 0..<bucketTotal where counts[i] > 0 { nonEmpty.append(i) }

        var palette = [UInt32]()
        palette.reserveCapacity(maxColors)

        if nonEmpty.count <= maxColors {
            // 颜色本来就少（纯色/图表界面）：桶平均值就是精确色，直接收下。
            for b in nonEmpty {
                let n = Int(counts[b])
                palette.append(UInt32((Int(sumR[b]) / n) << 16 | (Int(sumG[b]) / n) << 8 | (Int(sumB[b]) / n)))
            }
        } else {
            // ---- 中位切分 ----
            var boxes: [(buckets: [Int], total: Int32)] = [(nonEmpty, Int32(pixelCount))]
            while boxes.count < maxColors {
                var pick = -1
                var bestTotal: Int32 = -1
                for (i, box) in boxes.enumerated() where box.buckets.count > 1 {
                    if box.total > bestTotal { bestTotal = box.total; pick = i }
                }
                guard pick >= 0 else { break }
                let box = boxes[pick]
                var minR = 31, maxR = 0, minG = 31, maxG = 0, minB = 31, maxB = 0
                for b in box.buckets {
                    let r = (b >> 10) & 31
                    let g = (b >> 5) & 31
                    let bl = b & 31
                    if r < minR { minR = r }; if r > maxR { maxR = r }
                    if g < minG { minG = g }; if g > maxG { maxG = g }
                    if bl < minB { minB = bl }; if bl > maxB { maxB = bl }
                }
                let spanR = maxR - minR, spanG = maxG - minG, spanB = maxB - minB
                let shift: Int = (spanR >= spanG && spanR >= spanB) ? 10 : (spanG >= spanB ? 5 : 0)
                let sorted = box.buckets.sorted { a, b in ((a >> shift) & 31) < ((b >> shift) & 31) }
                let half = box.total / 2
                var acc: Int32 = 0
                var split = 1
                for (i, b) in sorted.enumerated() {
                    acc += counts[b]
                    if acc >= half { split = i + 1; break }
                }
                if split >= sorted.count { split = sorted.count - 1 }
                if split < 1 { split = 1 }
                let left = Array(sorted[0..<split])
                let right = Array(sorted[split...])
                var leftTotal: Int32 = 0
                for b in left { leftTotal += counts[b] }
                boxes[pick] = (left, leftTotal)
                boxes.append((right, box.total - leftTotal))
            }
            for box in boxes {
                var nr = 0, ng = 0, nb = 0
                for b in box.buckets {
                    nr += Int(sumR[b]); ng += Int(sumG[b]); nb += Int(sumB[b])
                }
                let n = max(Int(box.total), 1)
                palette.append(UInt32((nr / n) << 16 | (ng / n) << 8 | (nb / n)))
            }

            // ---- k-means 精修（2 轮）：只在非空色桶上做，像素级加权，代价约 2–3ms ----
            let k = palette.count
            var pr = [Int](repeating: 0, count: k), pg = [Int](repeating: 0, count: k), pb = [Int](repeating: 0, count: k)
            for j in 0..<k {
                pr[j] = Int((palette[j] >> 16) & 255)
                pg[j] = Int((palette[j] >> 8) & 255)
                pb[j] = Int(palette[j] & 255)
            }
            let bucketCount = nonEmpty.count
            var br = [Int](repeating: 0, count: bucketCount)
            var bg = br, bb = br, bn = br
            for (i, b) in nonEmpty.enumerated() {
                let n = Int(counts[b])
                br[i] = Int(sumR[b]) / n
                bg[i] = Int(sumG[b]) / n
                bb[i] = Int(sumB[b]) / n
                bn[i] = n
            }
            var accR = [Int](repeating: 0, count: k)
            var accG = accR, accB = accR, accN = accR
            for _ in 0..<kmeansRefineIterations {
                for j in 0..<k { accR[j] = 0; accG[j] = 0; accB[j] = 0; accN[j] = 0 }
                for i in 0..<bucketCount {
                    let r = br[i], g = bg[i], bl = bb[i]
                    var bestJ = 0
                    var bestD = Int.max
                    for j in 0..<k {
                        let d = colorDist(r, g, bl, pr[j], pg[j], pb[j])
                        if d < bestD { bestD = d; bestJ = j }
                    }
                    let n = bn[i]
                    accR[bestJ] += r * n; accG[bestJ] += g * n; accB[bestJ] += bl * n; accN[bestJ] += n
                }
                for j in 0..<k where accN[j] > 0 {
                    pr[j] = accR[j] / accN[j]
                    pg[j] = accG[j] / accN[j]
                    pb[j] = accB[j] / accN[j]
                    palette[j] = UInt32(pr[j] << 16 | pg[j] << 8 | pb[j])
                }
            }
        }

        let bits: Int
        var b2 = 2
        while (1 << b2) < max(2, palette.count), b2 < 8 { b2 += 1 }
        bits = b2
        let paletteSize = 1 << bits
        if palette.count < paletteSize {
            palette.append(contentsOf: repeatElement(0, count: paletteSize - palette.count))
        }

        // ---- 完整查找表：任何 5 位 RGB 组合 → 最近调色板索引 ----
        // 不能只填出现过的桶：抖动后的颜色会落到原本空着的桶里。
        let lut = buildNearestLUT(palette: palette, counts: counts, sumR: sumR, sumG: sumG, sumB: sumB)
        return PaletteContext(palette: palette, minCodeSize: bits, lut: lut)
    }

    /// 完整查找表：任意 5 位 RGB 组合 → 最近调色板索引。
    /// 32768 × ≤256 次距离比较用 SIMD8 一次算 8 个颜色（8.4M 次比较 ≈ 5.5ms）。
    private static func buildNearestLUT(palette: [UInt32],
                                        counts: [Int32], sumR: [Int32], sumG: [Int32], sumB: [Int32]) -> [UInt8] {
        let bucketTotal = 32768
        let k = max(1, palette.count)
        let chunks = (k + 7) / 8
        var pR = [SIMD8<Int32>](repeating: SIMD8<Int32>(repeating: 0), count: chunks)
        var pG = pR, pB = pR
        for c in 0..<chunks {
            var rr = SIMD8<Int32>(repeating: 0), gg = rr, bb = rr
            for l in 0..<8 {
                let col = palette[min(c * 8 + l, k - 1)]
                rr[l] = Int32((col >> 16) & 255)
                gg[l] = Int32((col >> 8) & 255)
                bb[l] = Int32(col & 255)
            }
            pR[c] = rr; pG[c] = gg; pB[c] = bb
        }
        let wR = SIMD8<Int32>(repeating: 2)
        let wG = SIMD8<Int32>(repeating: 4)
        let wB = SIMD8<Int32>(repeating: 3)

        var lut = [UInt8](repeating: 0, count: bucketTotal)
        counts.withUnsafeBufferPointer { cBuf in
            sumR.withUnsafeBufferPointer { rBuf in
                sumG.withUnsafeBufferPointer { gBuf in
                    sumB.withUnsafeBufferPointer { bBuf in
                        pR.withUnsafeBufferPointer { prBuf in
                            pG.withUnsafeBufferPointer { pgBuf in
                                pB.withUnsafeBufferPointer { pbBuf in
                                    lut.withUnsafeMutableBufferPointer { outBuf in
                                        for b in 0..<bucketTotal {
                                            let vr: Int32, vg: Int32, vb: Int32
                                            let n = cBuf[b]
                                            if n > 0 {
                                                vr = Int32(rBuf[b] / n)
                                                vg = Int32(gBuf[b] / n)
                                                vb = Int32(bBuf[b] / n)
                                            } else {
                                                vr = Int32((((b >> 10) & 31) << 3) | 4)
                                                vg = Int32((((b >> 5) & 31) << 3) | 4)
                                                vb = Int32(((b & 31) << 3) | 4)
                                            }
                                            let vrV = SIMD8<Int32>(repeating: vr)
                                            let vgV = SIMD8<Int32>(repeating: vg)
                                            let vbV = SIMD8<Int32>(repeating: vb)
                                            var bestD = Int32.max
                                            var bestIdx = 0
                                            for ch in 0..<chunks {
                                                let dr = vrV &- prBuf[ch]
                                                let dg = vgV &- pgBuf[ch]
                                                let db = vbV &- pbBuf[ch]
                                                let d = (dr &* dr &* wR) &+ (dg &* dg &* wG) &+ (db &* db &* wB)
                                                let mn = d.min()
                                                if mn < bestD {
                                                    bestD = mn
                                                    let base = ch * 8
                                                    for l in 0..<8 where d[l] == mn {
                                                        bestIdx = base + l
                                                        break
                                                    }
                                                }
                                            }
                                            outBuf[b] = UInt8(bestIdx)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return lut
    }

    // MARK: - 轻度锐化（录制抓帧）

    /// 轻度亮度 unsharp mask：`原值 + amount × (亮度 − 四邻域平均亮度)`，RGB 三通道加同一个增量（不产生彩边）。
    /// 只增强 1px 尺度的边缘对比，让文字/发丝/轮廓在 256 色 + 抖动之后仍然立得住。约 2–3ms/百万像素。
    private static func sharpenLuma(_ bgra: [UInt8], width: Int, height: Int, amount: Double) -> [UInt8] {
        let pixelCount = width * height
        guard width >= 3, height >= 3, pixelCount > 0 else { return bgra }
        var out = bgra
        let amountQ = Int((max(0, min(2, amount)) * 256).rounded())
        let lum = UnsafeMutablePointer<Int16>.allocate(capacity: pixelCount)
        defer { lum.deallocate() }
        bgra.withUnsafeBufferPointer { src in
            var i = 0
            for p in 0..<pixelCount {
                lum[p] = Int16((77 * Int(src[i + 2]) + 150 * Int(src[i + 1]) + 29 * Int(src[i]) + 128) >> 8)
                i += 4
            }
            out.withUnsafeMutableBufferPointer { dst in
                for y in 1..<(height - 1) {
                    let row = y * width
                    var i = (row + 1) * 4
                    for x in 1..<(width - 1) {
                        let c = Int(lum[row + x])
                        let blur = (Int(lum[row + x - 1]) + Int(lum[row + x + 1])
                            + Int(lum[row - width + x]) + Int(lum[row + width + x]) + 4 * c + 4) >> 3
                        let d = ((c - blur) * amountQ + 128) >> 8
                        if d != 0 {
                            let r = Int(dst[i + 2]) + d
                            let g = Int(dst[i + 1]) + d
                            let b = Int(dst[i]) + d
                            dst[i + 2] = UInt8(r < 0 ? 0 : (r > 255 ? 255 : r))
                            dst[i + 1] = UInt8(g < 0 ? 0 : (g > 255 ? 255 : g))
                            dst[i] = UInt8(b < 0 ? 0 : (b > 255 ? 255 : b))
                        }
                        i += 4
                    }
                }
            }
        }
        return out
    }

    // MARK: - 像素映射（查找表 + 抖动）

    /// 把 BGRA 映射成调色板索引。
    /// - `raw`：原始像素（只用于和上一帧逐像素比对，决定能不能沿用上一帧索引）；
    /// - `work`：取色 / 算量化误差用的像素（录制时是轻度锐化后的版本；其它场景与 raw 同一份）；
    /// - `anchorPixels` / `anchorIndices` 非 nil 时：原始像素与上一帧一致的，直接沿用上一帧索引（静止区域不乱闪）；
    /// - `dither > 0` 时：蛇形 Atkinson 误差扩散（6 个邻点各分 1/8 误差，余下 1/4 丢弃 —— 颗粒比 FS 少，
    ///   边缘与暗部更干净）。误差按 16 倍定点数存在当前行 / 下一行 / 下两行三通道缓冲里。
    private static func mapPixels(raw: [UInt8], work: [UInt8], width: Int, height: Int,
                                  context: PaletteContext, anchorPixels: [UInt8]?, anchorIndices: [UInt8]?,
                                  dither: Double) -> [UInt8] {
        let pixelCount = width * height
        let lut = context.lut
        let pR = context.pr8, pG = context.pg8, pB = context.pb8
        let strengthQ = max(0, min(256, Int((dither * 256).rounded())))
        var out = [UInt8](repeating: 0, count: pixelCount)

        // 锚点指针：仅当长度匹配时启用
        let useAnchor = (anchorPixels?.count ?? 0) >= pixelCount * 4 && (anchorIndices?.count ?? 0) >= pixelCount

        if strengthQ == 0 {
            raw.withUnsafeBufferPointer { rawBuf in
                work.withUnsafeBufferPointer { src in
                    out.withUnsafeMutableBufferPointer { dst in
                        lut.withUnsafeBufferPointer { table in
                            if useAnchor, let aPix = anchorPixels, let aIdx = anchorIndices {
                                aPix.withUnsafeBufferPointer { ap in
                                    aIdx.withUnsafeBufferPointer { ai in
                                        var i = 0
                                        for p in 0..<pixelCount {
                                            if rawBuf[i] == ap[i], rawBuf[i + 1] == ap[i + 1], rawBuf[i + 2] == ap[i + 2] {
                                                dst[p] = ai[p]
                                            } else {
                                                let b = Int(src[i]) >> 3
                                                let g = Int(src[i + 1]) >> 3
                                                let r = Int(src[i + 2]) >> 3
                                                dst[p] = table[(r << 10) | (g << 5) | b]
                                            }
                                            i += 4
                                        }
                                    }
                                }
                            } else {
                                var i = 0
                                for p in 0..<pixelCount {
                                    let b = Int(src[i]) >> 3
                                    let g = Int(src[i + 1]) >> 3
                                    let r = Int(src[i + 2]) >> 3
                                    dst[p] = table[(r << 10) | (g << 5) | b]
                                    i += 4
                                }
                            }
                        }
                    }
                }
            }
            return out
        }

        // 三行误差缓冲（当前行 r0 / 下一行 r1 / 下两行 r2）；每读一个位置顺手清零，行尾轮换指针。
        // 列偏移 ±2 → 每行要 w+4 个位置，再加 3 个通道。
        let rowStride = width + 4
        let rowSize = rowStride * 3
        let rowA = UnsafeMutablePointer<Int>.allocate(capacity: rowSize)
        let rowB = UnsafeMutablePointer<Int>.allocate(capacity: rowSize)
        let rowC = UnsafeMutablePointer<Int>.allocate(capacity: rowSize)
        rowA.initialize(repeating: 0, count: rowSize)
        rowB.initialize(repeating: 0, count: rowSize)
        rowC.initialize(repeating: 0, count: rowSize)
        defer { rowA.deallocate(); rowB.deallocate(); rowC.deallocate() }
        var r0 = rowA, r1 = rowB, r2 = rowC

        raw.withUnsafeBufferPointer { rawBuf in
            work.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    lut.withUnsafeBufferPointer { table in
                        pR.withUnsafeBufferPointer { pRbuf in
                            pG.withUnsafeBufferPointer { pGbuf in
                                pB.withUnsafeBufferPointer { pBbuf in
                                    withOptionalBuffer(anchorPixels, useAnchor) { ap in
                                        withOptionalBuffer(anchorIndices, useAnchor) { ai in
                                            let aPix = useAnchor ? ap : nil
                                            let aIdx = useAnchor ? ai : nil
                                            for y in 0..<height {
                                                let forward = (y & 1) == 0
                                                let dir = forward ? 1 : -1
                                                let rowBase = y * width * 4
                                                let dstBase = y * width
                                                let cR = r0, cG = r0 + rowStride, cB = r0 + rowStride * 2
                                                let nR = r1, nG = r1 + rowStride, nB = r1 + rowStride * 2
                                                let mR = r2, mG = r2 + rowStride, mB = r2 + rowStride * 2
                                                for xi0 in 0..<width {
                                                    let x = forward ? xi0 : (width - 1 - xi0)
                                                    let o = rowBase + x * 4
                                                    let xi = x + 2
                                                    let r0v = clampByte(Int(src[o + 2]) + ((cR[xi] + 8) >> 4))
                                                    let g0v = clampByte(Int(src[o + 1]) + ((cG[xi] + 8) >> 4))
                                                    let b0v = clampByte(Int(src[o]) + ((cB[xi] + 8) >> 4))
                                                    cR[xi] = 0; cG[xi] = 0; cB[xi] = 0
                                                    let p = dstBase + x
                                                    let idx: Int
                                                    if let aPix = aPix, let aIdx = aIdx,
                                                       rawBuf[o] == aPix[o], rawBuf[o + 1] == aPix[o + 1], rawBuf[o + 2] == aPix[o + 2] {
                                                        idx = Int(aIdx[p])
                                                    } else {
                                                        idx = Int(table[((r0v >> 3) << 10) | ((g0v >> 3) << 5) | (b0v >> 3)])
                                                    }
                                                    dst[p] = UInt8(idx)
                                                    let er = ((r0v - pRbuf[idx]) * strengthQ) >> 8
                                                    let eg = ((g0v - pGbuf[idx]) * strengthQ) >> 8
                                                    let eb = ((b0v - pBbuf[idx]) * strengthQ) >> 8
                                                    // Atkinson：6 个邻点各 1/8（定点 ×16 → 存 2e）；按扫描方向镜像
                                                    cR[xi + dir] += er * 2; cG[xi + dir] += eg * 2; cB[xi + dir] += eb * 2
                                                    cR[xi + 2 * dir] += er * 2; cG[xi + 2 * dir] += eg * 2; cB[xi + 2 * dir] += eb * 2
                                                    nR[xi - dir] += er * 2; nG[xi - dir] += eg * 2; nB[xi - dir] += eb * 2
                                                    nR[xi] += er * 2; nG[xi] += eg * 2; nB[xi] += eb * 2
                                                    nR[xi + dir] += er * 2; nG[xi + dir] += eg * 2; nB[xi + dir] += eb * 2
                                                    mR[xi] += er * 2; mG[xi] += eg * 2; mB[xi] += eb * 2
                                                }
                                                let old = r0
                                                r0 = r1
                                                r1 = r2
                                                r2 = old
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    /// 有可选数组时在它的缓冲区指针上跑闭包；nil 时传 nil 指针（避免到处解包）。
    @inline(__always)
    private static func withOptionalBuffer<R>(_ array: [UInt8]?, _ enabled: Bool,
                                              _ body: (UnsafePointer<UInt8>?) -> R) -> R {
        guard enabled, let array else { return body(nil) }
        return array.withUnsafeBufferPointer { body($0.baseAddress) }
    }

    @inline(__always)
    private static func clampByte(_ v: Int) -> Int {
        v < 0 ? 0 : (v > 255 ? 255 : v)
    }

    // MARK: - LZW

    /// 索引像素 → GIF 图像数据块（minCodeSize + ≤255 字节分块 + 结束 0）。
    ///
    /// ★ 最容易写错的是**码长升位点**：
    /// - 编码端：每插入一个新码、nextCode 自增后，判断 `nextCode == (1 << codeSize) + 1` 才升位；
    /// - 解码端：每新增一项、next 自增后，判断 `next == (1 << codeSize)` 才升位。
    /// 编码端比解码端早一步（字典领先一项），所以阈值差 1。写错一位 → 自己的解码器"自洽"，
    /// 但系统解码器全部解错（前几百像素正常、之后错位）。
    static func lzwCompress(indices: [UInt8], minCodeSize: Int) -> [UInt8] {
        guard !indices.isEmpty else {
            return [UInt8(minCodeSize), 0]
        }
        let clearCode = 1 << minCodeSize
        let eoiCode = clearCode + 1
        var codeSize = minCodeSize + 1
        var nextCode = eoiCode + 1

        var out = [UInt8]()
        out.reserveCapacity(indices.count / 2 + 64)
        out.append(UInt8(minCodeSize))

        var block = [UInt8]()
        block.reserveCapacity(255)
        var bitBuffer: UInt32 = 0
        var bitCount = 0

        func flushBlock() {
            guard !block.isEmpty else { return }
            out.append(UInt8(block.count))
            out.append(contentsOf: block)
            block.removeAll(keepingCapacity: true)
        }

        func putByte(_ byte: UInt8) {
            block.append(byte)
            if block.count == 255 { flushBlock() }
        }

        func emit(_ code: Int) {
            bitBuffer |= UInt32(code) << UInt32(bitCount)
            bitCount += codeSize
            while bitCount >= 8 {
                putByte(UInt8(bitBuffer & 0xFF))
                bitBuffer >>= 8
                bitCount -= 8
            }
        }

        var dict = [Int: Int](minimumCapacity: 4096)
        emit(clearCode)

        var prefix = Int(indices[0])
        if indices.count > 1 {
            for i in 1..<indices.count {
                let c = Int(indices[i])
                let key = (prefix << 8) | c
                if let code = dict[key] {
                    prefix = code
                    continue
                }
                emit(prefix)
                if nextCode < 4096 {
                    dict[key] = nextCode
                    nextCode += 1
                    if nextCode == (1 << codeSize) + 1, codeSize < 12 {
                        codeSize += 1
                    }
                } else {
                    emit(clearCode)
                    dict.removeAll(keepingCapacity: true)
                    codeSize = minCodeSize + 1
                    nextCode = eoiCode + 1
                }
                prefix = c
            }
        }
        emit(prefix)
        emit(eoiCode)

        while bitCount > 0 {
            putByte(UInt8(bitBuffer & 0xFF))
            bitBuffer >>= 8
            bitCount -= 8
        }
        flushBlock()
        out.append(0)   // 块终止符
        return out
    }

    // MARK: - GIF89a 写出

    /// 写整段 GIF89a。每帧都是整幅替换（disposal=1 + 局部调色板 + 全画幅），不做帧间差分。
    static func encode(_ anim: GifAnimation) -> Data {
        var data = Data()
        guard anim.width > 0, anim.height > 0, !anim.frames.isEmpty else { return data }

        data.append(contentsOf: Array("GIF89a".utf8))

        // 逻辑屏描述符：packed = 0xF7（有全局色表 / 256 色 / 色深 8）
        appendUInt16(&data, anim.width)
        appendUInt16(&data, anim.height)
        data.append(0xF7)
        data.append(0)      // 背景色索引
        data.append(0)      // 像素宽高比

        // 全局调色板 256×3：用第一帧调色板兜底，只为兼容老解码器。
        var global = [UInt32](repeating: 0, count: 256)
        let first = anim.frames[0].palette
        for i in 0..<min(first.count, 256) { global[i] = first[i] }
        for color in global {
            data.append(UInt8((color >> 16) & 0xFF))
            data.append(UInt8((color >> 8) & 0xFF))
            data.append(UInt8(color & 0xFF))
        }

        if anim.loop {
            // NETSCAPE2.0 扩展块，循环次数 0 = 无限
            data.append(contentsOf: [0x21, 0xFF, 0x0B])
            data.append(contentsOf: Array("NETSCAPE2.0".utf8))
            data.append(contentsOf: [0x03, 0x01, 0x00, 0x00, 0x00])
        }

        for frame in anim.frames {
            // 图形控制块：disposal=1（留在原位）、无透明
            let delay = max(2, Int((Double(frame.delayMs) / 10.0).rounded()))
            data.append(contentsOf: [0x21, 0xF9, 0x04, 0x04])
            appendUInt16(&data, min(delay, 65535))
            data.append(0)      // 透明色索引
            data.append(0)

            // 图像描述符：整幅画、带局部调色板
            data.append(0x2C)
            appendUInt16(&data, 0)
            appendUInt16(&data, 0)
            appendUInt16(&data, anim.width)
            appendUInt16(&data, anim.height)
            data.append(UInt8(0x80 | max(0, min(7, frame.minCodeSize - 1))))

            // 局部调色板
            let count = 1 << frame.minCodeSize
            for i in 0..<count {
                let color = i < frame.palette.count ? frame.palette[i] : 0
                data.append(UInt8((color >> 16) & 0xFF))
                data.append(UInt8((color >> 8) & 0xFF))
                data.append(UInt8(color & 0xFF))
            }

            data.append(contentsOf: lzwCompress(indices: frame.indices, minCodeSize: frame.minCodeSize))
        }

        data.append(0x3B)   // trailer
        return data
    }

    private static func appendUInt16(_ data: inout Data, _ value: Int) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }
}
