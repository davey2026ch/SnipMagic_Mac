import AppKit

final class EditorTab {
    let id: UUID
    private(set) var title: String
    var baseImage: CGImage
    var annotations: [Annotation]
    var isSaved: Bool
    var savedURL: URL?
    private(set) var sequence: Int

    /// 非空 = 动图页签（GIF 录制产物）。`baseImage` 用第一帧兜底，
    /// 让"像素尺寸 / 对比模式 / 全部保存"这些通用路径不用特判。
    /// 动图页签不参与标注编辑 —— 画布整块交给 `GifPlayerView`。
    var gif: GifAnimation?
    var gifFrame: Int = 0
    var gifLoop: Bool = false
    var gifStripScroll: CGFloat = 0

    var isGIF: Bool { gif != nil }

    init(sequence: Int, image: CGImage, title: String? = nil) {
        self.id = UUID()
        self.sequence = sequence
        self.title = title ?? "P\(sequence)"
        self.baseImage = image
        self.annotations = []
        self.isSaved = false
        self.savedURL = nil
    }

    var pixelSize: CGSize {
        CGSize(width: baseImage.width, height: baseImage.height)
    }

    var displayTitle: String {
        title
    }

    var hasUnsavedChanges: Bool {
        !isSaved || !annotations.isEmpty && !isSaved
    }

    func markUnsaved() {
        isSaved = false
    }

    func markSaved(url: URL) {
        isSaved = true
        savedURL = url
        title = url.deletingPathExtension().lastPathComponent
    }

    func renameForSave(_ name: String, url: URL) {
        savedURL = url
        title = name
        isSaved = true
    }

    /// Flatten base image + annotations into a single CGImage at original pixel size.
    /// `excluding` drops one annotation from the render — used when copying the
    /// region "framed" by a drawn shape, so the frame's own outline is not
    /// baked into the copied pixels.
    func renderComposite(includeCursorArea: Bool = true, excluding excluded: Annotation? = nil) -> CGImage? {
        Self.composite(baseImage: baseImage, annotations: annotations, excluding: excluded)
    }

    /// 把「底图 + 标注」烘成一张图。动图页签的每一帧也走这里（GIF 帧本质就是静态图）。
    static func composite(baseImage: CGImage, annotations: [Annotation],
                          excluding excluded: Annotation? = nil) -> CGImage? {
        let size = CGSize(width: baseImage.width, height: baseImage.height)
        guard size.width > 0, size.height > 0 else { return nil }
        let width = Int(size.width)
        let height = Int(size.height)

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        // Draw base image in unflipped CG coords (image top == bitmap top).
        ctx.interpolationQuality = .high
        ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))

        // Bitmap annotations (paste / mosaic) must be drawn in unflipped space —
        // CGContext.draw after a y-flip would invert them.
        var vectorAnnotations: [Annotation] = []
        for ann in annotations where ann.id != excluded?.id {
            switch ann.kind {
            case .pastedImage(let origin, let imgSize, let image):
                let cgRect = CGRect(
                    x: origin.x,
                    y: size.height - origin.y - imgSize.height,
                    width: imgSize.width,
                    height: imgSize.height
                )
                // 1:1 时不插值：高质量缩放在边缘会采到图外（透明），
                // 四周就多出一圈发亮的细线、字也发虚。
                AnnotationRenderer.drawPastedImage(image, in: cgRect, ctx: ctx, flipped: false)
            case .mosaic(let rect, _, let snapshot):
                let r = rect.standardized
                let cgRect = CGRect(x: r.minX, y: size.height - r.maxY, width: r.width, height: r.height)
                ctx.interpolationQuality = .none
                ctx.draw(snapshot, in: cgRect)
            default:
                vectorAnnotations.append(ann)
            }
        }

        // Flip to top-left origin so vector annotation coordinates match the editor canvas.
        if !vectorAnnotations.isEmpty {
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            let nsctx = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsctx
            for ann in vectorAnnotations {
                AnnotationRenderer.draw(ann, in: ctx, flipped: true)
            }
            NSGraphicsContext.restoreGraphicsState()
        }

        return ctx.makeImage()
    }

    func renderRegion(_ rect: CGRect, excluding excluded: Annotation? = nil) -> CGImage? {
        guard let full = renderComposite(excluding: excluded) else { return nil }
        let clamped = rect.integral.intersection(CGRect(x: 0, y: 0, width: full.width, height: full.height))
        guard clamped.width >= 1, clamped.height >= 1 else { return nil }
        // CGImage.cropping uses top-left origin — matches annotation coords.
        return full.cropping(to: clamped)
    }
}

enum AnnotationRenderer {
    static func draw(_ ann: Annotation, in ctx: CGContext, flipped: Bool) {
        ctx.saveGState()
        defer { ctx.restoreGState() }

        if flipped {
            // ctx already has top-left origin via caller's flip.
        }

        let color = ann.color
        ctx.setFillColor(color.cgColor)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(ann.lineWidth)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        switch ann.kind {
        case .arrow(let start, let end):
            drawArrow(ctx: ctx, start: start, end: end, color: color, lineWidth: ann.lineWidth)
        case .line(let start, let end):
            ctx.beginPath()
            ctx.move(to: start)
            ctx.addLine(to: end)
            ctx.strokePath()
        case .pen(let points):
            guard let first = points.first else { break }
            ctx.beginPath()
            ctx.move(to: first)
            for p in points.dropFirst() {
                ctx.addLine(to: p)
            }
            ctx.strokePath()
        case .rect(let rect, let rounded):
            let path = rounded
                ? CGPath(roundedRect: rect, cornerWidth: min(rect.width, rect.height) * 0.15,
                         cornerHeight: min(rect.width, rect.height) * 0.15, transform: nil)
                : CGPath(rect: rect, transform: nil)
            ctx.addPath(path)
            ctx.strokePath()
        case .ellipse(let rect):
            ctx.strokeEllipse(in: rect)
        case .solidRect(let rect, let rounded):
            if rounded {
                let r = min(rect.width, rect.height) * 0.15
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
                ctx.fillPath()
            } else {
                ctx.fill(rect)
            }
        case .solidEllipse(let rect):
            ctx.fillEllipse(in: rect)
        case .text:
            drawText(ann, in: ctx, color: color)
        case .number(let center, let value):
            let r: CGFloat = 22
            let circle = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: circle)
            let text = "\(value)"
            let font = NSFont.boldSystemFont(ofSize: 20)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.white
            ]
            let ns = text as NSString
            let sz = ns.size(withAttributes: attrs)
            ns.draw(at: CGPoint(x: center.x - sz.width / 2, y: center.y - sz.height / 2), withAttributes: attrs)
        case .mosaic(let rect, _, let snapshot):
            let imgRect = rect.standardized
            NSImage(cgImage: snapshot, size: imgRect.size).draw(in: imgRect)
        case .pastedImage(let origin, let size, let image):
            // 与画布走同一个入口：1:1 时最近邻、不采到图外，保证贴进来的像素和剪贴板里的一模一样。
            AnnotationRenderer.drawPastedImage(
                image, in: CGRect(origin: origin, size: size), ctx: ctx, flipped: flipped)
        }
    }

    /// 位图图层（粘贴 / 剪切选区 / 抠图结果）统一从这里画。
    ///
    /// 两件必须做的事：
    /// 1. **1:1 时用最近邻**（`interpolationQuality = .none`）—— 高质量缩放在
    ///    图层边缘会采到图外（透明），四周多出一圈更亮的细线、图里的字也会发虚。
    ///    只有图层被用户拖控制点改过大小（非 1:1）才退回平滑插值。
    /// 2. **flipped 上下文里直接 `draw` 会上下颠倒** —— 先就地翻回来再画。
    static func drawPastedImage(_ image: CGImage, in rect: CGRect, ctx: CGContext, flipped: Bool) {
        let exact = abs(rect.width - CGFloat(image.width)) < 0.01
            && abs(rect.height - CGFloat(image.height)) < 0.01
        ctx.saveGState()
        ctx.interpolationQuality = exact ? .none : .high
        if flipped {
            ctx.translateBy(x: rect.minX, y: rect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
        } else {
            ctx.draw(image, in: rect)
        }
        ctx.restoreGState()
    }

    // MARK: - 文本框：排版 + 绘制

    /// 文字与框边之间留的白边（四边相同）。
    static let textPadding: CGFloat = 4

    private static let textDrawOptions: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]

    static func textAttributes(fontSize: CGFloat, bold: Bool, color: NSColor) -> [NSAttributedString.Key: Any] {
        let font: NSFont = bold ? .boldSystemFont(ofSize: fontSize) : .systemFont(ofSize: fontSize)
        let paragraph = NSMutableParagraphStyle()
        // 到框宽就按"词"折行；中文没有空格，系统会在字与字之间断开。
        paragraph.lineBreakMode = .byWordWrapping
        return [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
    }

    /// 文字排出来有多大。
    /// - `maxWidth == nil`：不换行，按最长的一行算宽、各行加起来算高（新插入文字时的默认框）。
    /// - 给了宽度：在这个宽度内自动换行后的实际占位。
    static func measureText(content: String, fontSize: CGFloat, bold: Bool, maxWidth: CGFloat?) -> CGSize {
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.isEmpty else { return .zero }
        let attrs = textAttributes(fontSize: fontSize, bold: bold, color: .black)
        guard let maxWidth = maxWidth, maxWidth.isFinite, maxWidth > 0 else {
            var width: CGFloat = 0
            var height: CGFloat = 0
            for line in normalized.components(separatedBy: "\n") {
                let s = (line as NSString).size(withAttributes: attrs)
                width = max(width, s.width)
                height += s.height
            }
            return CGSize(width: ceil(width), height: ceil(height))
        }
        let rect = (normalized as NSString).boundingRect(
            with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
            options: textDrawOptions, attributes: attrs
        )
        return CGSize(width: ceil(min(maxWidth, rect.width)), height: ceil(rect.height))
    }

    /// 文字框：有底色就先把整个框铺满，再把文字从框顶往下排（到框宽自动换行）。
    private static func drawText(_ ann: Annotation, in ctx: CGContext, color: NSColor) {
        guard case .text(_, _, let content, let fontSize, let bold, let backgroundColor) = ann.kind else { return }
        let frame = ann.textFrame
        if let backgroundColor {
            // 文字底色（可能是任意颜色，也可能半透明）；nil = 不铺底。
            ctx.setFillColor((backgroundColor.usingColorSpace(.sRGB) ?? backgroundColor).cgColor)
            ctx.fill(frame)
        }
        let attrs = textAttributes(fontSize: fontSize, bold: bold, color: color)
        let inner = frame.insetBy(dx: textPadding, dy: textPadding)
        (content as NSString).draw(with: inner, options: textDrawOptions, attributes: attrs)
    }

    private static func drawArrow(ctx: CGContext, start: CGPoint, end: CGPoint, color: NSColor, lineWidth: CGFloat) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let len = max(hypot(dx, dy), 0.001)
        let ux = dx / len
        let uy = dy / len

        // WeChat-style: thick round shaft + large solid triangular head.
        let shaft = max(lineWidth, 5)
        let headWidth = max(shaft * 2.6, 14)
        let headLength = max(shaft * 3.2, 18)

        let headBase = CGPoint(x: end.x - ux * headLength, y: end.y - uy * headLength)
        let px = -uy
        let py = ux

        ctx.setFillColor(color.cgColor)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // Shaft
        ctx.setLineWidth(shaft)
        ctx.beginPath()
        ctx.move(to: start)
        ctx.addLine(to: headBase)
        ctx.strokePath()

        // Solid arrow head
        let left = CGPoint(x: headBase.x + px * headWidth / 2, y: headBase.y + py * headWidth / 2)
        let right = CGPoint(x: headBase.x - px * headWidth / 2, y: headBase.y - py * headWidth / 2)
        ctx.beginPath()
        ctx.move(to: end)
        ctx.addLine(to: left)
        ctx.addLine(to: right)
        ctx.closePath()
        ctx.fillPath()
    }

    static func numberString(_ value: Int) -> String {
        let circled = ["①","②","③","④","⑤","⑥","⑦","⑧","⑨","⑩",
                       "⑪","⑫","⑬","⑭","⑮","⑯","⑰","⑱","⑲","⑳"]
        if value >= 1 && value <= circled.count {
            return circled[value - 1]
        }
        return "\(value)"
    }
}
