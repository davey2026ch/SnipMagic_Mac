import AppKit

/// Scroll view that turns ⌘ + mouse wheel (and trackpad pinch) into image
/// zoom instead of scrolling. Plain wheel / trackpad scrolling still works.
/// Zooming the canvas view keeps annotation editing fully functional — the
/// canvas geometry simply runs at a different points-per-pixel ratio.
/// For document views that are not a CanvasView (e.g. the compare pane's
/// plain container), set `onZoom` to handle the zoom yourself.
final class ZoomableScrollView: NSScrollView {
    /// Fallback zoom handler for non-canvas document views. Receives a
    /// multiplicative factor (> 1 = zoom in).
    var onZoom: ((CGFloat) -> Void)?

    private func handleWheelZoom(deltaY: CGFloat) {
        // User preference: wheel up (away) = zoom out, wheel down (toward) = zoom in.
        let factor: CGFloat = deltaY > 0 ? 1 / 1.1 : 1.1
        performZoom(factor: factor)
    }

    private func performZoom(factor: CGFloat) {
        if let canvas = documentView as? CanvasView {
            canvas.zoom(byFactor: factor)
        } else {
            onZoom?(factor)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        // ⌘ + wheel → zoom (matches the user's muscle memory from browsers/Preview).
        if event.modifierFlags.contains(.command), event.deltaY != 0 {
            handleWheelZoom(deltaY: event.deltaY)
            return
        }
        super.scrollWheel(with: event)
    }

    override func magnify(with event: NSEvent) {
        // Trackpad pinch also zooms — it is the same intent.
        if event.magnification != 0 {
            performZoom(factor: 1 + event.magnification)
        }
    }
}

/// Drawings and hit-testing on the screenshot canvas. Coordinates are image pixels.
final class CanvasView: NSView {
    /// Breathing room around the screenshot inside the scroll view.
    static let canvasPadding: CGFloat = 28

    var tab: EditorTab? {
        didSet {
            // 涂抹记的是图像坐标，换到另一张图就没意义了。
            // 但撤销/重做会把同一个 tab 再赋一次值 —— 那种情况必须保留，
            // 否则刚恢复出来的涂抹痕迹会被自己抹掉（这正是「撤销对刷子不生效」的成因）。
            if tab !== oldValue {
                // 涂抹记的是图像坐标，换到另一张图就没意义了；选区同理
                // （框在 A 图上、切到 B 图还留着，⌘C 会复制到 B 的内容）。
                clearEraseStrokes()
                clearSelection()
            }
            updateFrameSize()
            needsDisplay = true
        }
    }
    var style = EditorStyle() {
        didSet { needsDisplay = true }
    }
    var selectedAnnotation: Annotation? {
        didSet { needsDisplay = true }
    }

    /// Selection rect drawn by the select tool (image pixels)
    private(set) var selectionRect: CGRect = .zero

    // MARK: - 消除画笔（「魔法消除」的涂抹选区）

    /// 打开后，画布上的拖动变成涂抹，而不是拉选区或画图形。
    var eraseBrushActive = false {
        didSet {
            if !eraseBrushActive { resetEraseStrokeInProgress() }
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }

    /// 刷子直径（图像像素）。对外一律用直径 —— 那才是用户能直接感觉到的大小；
    /// 内部画圆/画线时才换算成半径。
    var eraseBrushDiameter: CGFloat = 26 {
        didSet { needsDisplay = true }
    }

    /// 已落笔的涂抹。
    private(set) var eraseStrokes: [EraseStroke] = []
    private var currentStroke: EraseStroke?
    private var isPaintingStroke = false

    var hasEraseStrokes: Bool { !eraseStrokes.isEmpty || currentStroke != nil }

    /// 清空涂抹痕迹。
    func clearEraseStrokes() {
        eraseStrokes.removeAll()
        resetEraseStrokeInProgress()
        needsDisplay = true
    }

    /// 撤销 / 重做要把涂抹整体换回去，所以给一个明确的写入口。
    func restoreEraseStrokes(_ strokes: [EraseStroke]) {
        eraseStrokes = strokes
        resetEraseStrokeInProgress()
        needsDisplay = true
    }

    private func resetEraseStrokeInProgress() {
        currentStroke = nil
        isPaintingStroke = false
    }

    /// 追加一个涂抹采样点。挨得太近的点直接丢掉 —— 既没必要，也会拖慢遮罩生成。
    private func appendErasePoint(_ point: CGPoint) {
        guard isPaintingStroke, var stroke = currentStroke else { return }
        if let last = stroke.points.last,
           hypot(point.x - last.x, point.y - last.y) < max(stroke.radius * 0.3, 2) {
            return
        }
        stroke.points.append(point)
        currentStroke = stroke
        needsDisplay = true
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if eraseBrushActive {
            addCursorRect(bounds, cursor: .crosshair)
        }
    }

    // In-progress drawing
    private var draftKind: AnnotationKind?
    private var draftColor: NSColor = .systemRed
    private var draftWidth: CGFloat = 4
    private var penPoints: [CGPoint] = []
    private var dragStart: CGPoint?
    private var dragEnd: CGPoint?
    private var isDragging = false
    private var isMovingSelection = false
    private var isResizing = false
    private var activeHandle: SelectionHandle = .body
    /// 选区（虚线框）自己的控制点拖动状态。选区不算文档内容 ——
    /// 缩放选区**不进撤销栈**，它只决定「下一步复制 / 剪切哪一块」。
    private var isResizingSelection = false
    private var selectionResizeStart: CGRect = .zero
    private var selectionActiveHandle: SelectionHandle = .body
    /// 拖文本框控制点之前的框与字号：拖动过程中每一步都从这个起点算，避免累积误差。
    private var textResizeStart: (box: CGRect, fontSize: CGFloat)?
    private var moveOffset: CGPoint = .zero
    private var selectionStart: CGPoint?
    private var selectionEnd: CGPoint?

    var onSelectionChanged: ((CGRect) -> Void)?
    var onAnnotationsChanged: (() -> Void)?
    var onTransientMessage: ((String) -> Void)?
    var onRequestTextInsert: ((CGPoint) -> Void)?
    var onRequestTextEdit: ((Annotation) -> Void)?
    var onStyleChanged: ((EditorStyle) -> Void)?
    var onRequestToolSwitch: ((ToolKind) -> Void)?

    private var draggedAnnotation: Annotation?
    /// 拖动开始时的鼠标位置与标注形状。每一步都从**起点**重算，
    /// 避免逐帧累加（尤其是图层位置要取整到整数像素，增量累加会越拖越偏）。
    private var annotationDragStart: CGPoint = .zero
    private var draggedStartKind: AnnotationKind?
    private var pendingLiftPoint: CGPoint?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// Ctrl+wheel / pinch zoom factor (1 = native logical size).
    private(set) var zoomScale: CGFloat = 1.0

    /// Display scale: canvas view size is in points; annotations stay in pixels.
    private var pixelScale: CGFloat {
        let s = window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2.0
        return max(s, 1.0)
    }

    /// Effective points-per-image-pixel after zoom (zoom in → smaller value).
    private var displayScale: CGFloat { pixelScale / zoomScale }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateFrameSize()
        needsDisplay = true
    }

    private func updateFrameSize() {
        let pad = Self.canvasPadding
        if let tab, tab.pixelSize.width > 0, tab.pixelSize.height > 0 {
            // Show at logical point size so a Retina capture is not drawn 2× larger
            // than the on-screen region the user selected.
            let s = displayScale
            let logical = CGSize(width: tab.pixelSize.width / s, height: tab.pixelSize.height / s)
            setFrameSize(NSSize(width: logical.width + pad * 2, height: logical.height + pad * 2))
        } else {
            setFrameSize(NSSize(width: 120, height: 120))
        }
    }

    func setContentSize(_ size: CGSize) {
        let pad = Self.canvasPadding
        let s = displayScale
        setFrameSize(NSSize(width: size.width / s + pad * 2, height: size.height / s + pad * 2))
        needsDisplay = true
    }

    /// Zoom by a multiplicative factor (⌘+wheel / trackpad pinch). Clamped to
    /// 10%…800% with a gentle snap back to 100%. The scroll view keeps the
    /// visible top-left anchored since the canvas origin stays at (0,0).
    func zoom(byFactor factor: CGFloat) {
        var new = zoomScale * factor
        new = min(8.0, max(0.1, new))
        if abs(new - 1.0) < 0.04 { new = 1.0 }
        guard new != zoomScale else { return }
        zoomScale = new
        updateFrameSize()
        needsDisplay = true
    }

    func clearSelection() {
        selectionRect = .zero
        selectionStart = nil
        selectionEnd = nil
        isMovingSelection = false
        isResizingSelection = false
        selectionResizeStart = .zero
        pendingLiftPoint = nil
        onSelectionChanged?(.zero)
        if !isDragging { restoreHoverCursor() }
        needsDisplay = true
    }

    /// 有效选区（至少 1×1 像素）。
    private var hasMarqueeSelection: Bool {
        selectionRect.width >= 1 && selectionRect.height >= 1
    }

    /// View point → image pixel coordinates.
    private func imagePoint(from event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        let s = displayScale
        let pad = Self.canvasPadding
        return CGPoint(x: (p.x - pad) * s, y: (p.y - pad) * s)
    }

    private func viewPoint(fromPixel p: CGPoint) -> CGPoint {
        let s = displayScale
        let pad = Self.canvasPadding
        return CGPoint(x: p.x / s + pad, y: p.y / s + pad)
    }

    private func viewRect(fromPixel r: CGRect) -> CGRect {
        let origin = viewPoint(fromPixel: r.origin)
        let s = displayScale
        return CGRect(x: origin.x, y: origin.y, width: r.width / s, height: r.height / s)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let tab else {
            NSColor.clear.setFill()
            dirtyRect.fill()
            return
        }

        let size = tab.pixelSize
        let pad = Self.canvasPadding
        let s = displayScale

        // Soft mat behind the screenshot so it reads as a card, not edge-to-edge.
        let imgViewSize = CGSize(width: size.width / s, height: size.height / s)
        let imgViewRect = CGRect(x: pad, y: pad, width: imgViewSize.width, height: imgViewSize.height)
        NSColor.white.setFill()
        NSBezierPath(roundedRect: imgViewRect.insetBy(dx: -1, dy: -1), xRadius: 2, yRadius: 2).fill()

        // Base image at logical size (never upscaled beyond 1 point per logical pixel)
        NSImage(cgImage: tab.baseImage, size: imgViewSize).draw(in: imgViewRect)

        // Annotations in pixel coordinates via context scale
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        cg.saveGState()
        cg.translateBy(x: pad, y: pad)
        cg.scaleBy(x: 1 / s, y: 1 / s)
        for ann in tab.annotations {
            AnnotationRenderer.draw(ann, in: cg, flipped: true)
        }
        cg.restoreGState()

        // Selected highlight (view coordinates)
        if let selected = selectedAnnotation {
            switch selected.kind {
            case .text:
                // 文本框：虚线框 + 小方块控制点（四角缩放、边中点调宽高、框内拖动）。
                let box = viewRect(fromPixel: selected.textFrame)
                let path = NSBezierPath(rect: box)
                path.lineWidth = 1
                path.setLineDash([3, 2], count: 2, phase: 0)
                NSColor.systemBlue.setStroke()
                path.stroke()
                drawTextHandles(for: selected)
            case .pastedImage:
                // 浮动图层：和选区用同一套「虚线框 + 黑色控制点」——
                // 它就是从选区变来的，长相一致用户才知道"还能接着拖 / 缩"。
                let box = viewRect(fromPixel: selected.boundingBox)
                drawMarqueeFrame(box)
                drawMarqueeHandles(for: box)
            default:
                let box = viewRect(fromPixel: selected.boundingBox.insetBy(dx: -2, dy: -2))
                NSColor.systemBlue.withAlphaComponent(0.9).setStroke()
                let path = NSBezierPath(rect: box)
                path.lineWidth = 1.5
                path.stroke()
                drawHandles(for: selected)
            }
        }

        // Selection rect (select tool rubber band / resizable marquee)
        if selectionRect.width > 0.5 || selectionRect.height > 0.5 {
            let vr = viewRect(fromPixel: selectionRect)
            drawMarqueeFrame(vr)
            if vr.width >= 3, vr.height >= 3 { drawMarqueeHandles(for: vr) }
            // 拖框 / 缩框时在框边上跟一个尺寸角标 —— 状态栏太远，改尺寸要能当场看数。
            if isResizingSelection || (isDragging && selectionStart != nil) {
                drawSizeBadge(for: vr, size: selectionRect.size)
            }
        }

        // 浮动图层拖控制点时同样给一个实时尺寸角标（20×10 → 25×15 要看得见）
        if isResizing, let ann = selectedAnnotation, case .pastedImage(_, let size, _) = ann.kind {
            drawSizeBadge(for: viewRect(fromPixel: ann.boundingBox), size: size)
        }

        // Draft shape while dragging (pixel space via scaled context)
        if isDragging, let start = dragStart, let end = dragEnd, draggedAnnotation == nil {
            cg.saveGState()
            cg.translateBy(x: pad, y: pad)
            cg.scaleBy(x: 1 / s, y: 1 / s)
            drawDraft(start: start, end: end)
            cg.restoreGState()
        }
        if !penPoints.isEmpty, style.tool == .pen {
            cg.saveGState()
            cg.translateBy(x: pad, y: pad)
            cg.scaleBy(x: 1 / s, y: 1 / s)
            drawPenDraft()
            cg.restoreGState()
        }

        // 刷子涂过的地方用半透明红标出来，提交前一目了然
        let strokes = eraseStrokes + (currentStroke.map { [$0] } ?? [])
        if !strokes.isEmpty {
            cg.saveGState()
            cg.translateBy(x: pad, y: pad)
            cg.scaleBy(x: 1 / s, y: 1 / s)
            drawEraseStrokes(strokes)
            cg.restoreGState()
        }
    }

    /// 把涂抹画成半透明红带。调用方已经把上下文缩放成图像像素坐标。
    private func drawEraseStrokes(_ strokes: [EraseStroke]) {
        NSColor.systemRed.withAlphaComponent(0.30).setFill()
        NSColor.systemRed.withAlphaComponent(0.30).setStroke()
        for stroke in strokes {
            guard let first = stroke.points.first else { continue }
            let path = NSBezierPath()
            path.lineWidth = stroke.radius * 2
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            if stroke.points.count == 1 {
                // 单点也要看得见 —— 画成圆点
                path.appendOval(in: CGRect(x: first.x - stroke.radius, y: first.y - stroke.radius,
                                           width: stroke.radius * 2, height: stroke.radius * 2))
                path.fill()
            } else {
                path.move(to: first)
                for point in stroke.points.dropFirst() { path.line(to: point) }
                path.stroke()
            }
        }
    }

    /// 选区 / 浮动图层的虚线框：先铺一道白线再压黑色虚线，
    /// 深色和浅色截图上都看得清（纯黑白虚线在白色截图上会"消失"）。
    private func drawMarqueeFrame(_ box: CGRect) {
        let r = box.insetBy(dx: -0.5, dy: -0.5)
        let under = NSBezierPath(rect: r)
        under.lineWidth = 1
        NSColor.white.setStroke()
        under.stroke()

        let dash = NSBezierPath(rect: r)
        dash.lineWidth = 1
        dash.setLineDash([4, 4], count: 2, phase: 0)
        NSColor.black.setStroke()
        dash.stroke()
    }

    /// 框上的 8 个控制点（4 角 + 4 边中点）：黑方块 + 白细边，和参考截图一致。
    /// 参数是**视图坐标**里的框。
    private func drawMarqueeHandles(for box: CGRect) {
        let side = Self.marqueeHandleSide
        for p in Self.marqueePoints(in: box) {
            let r = NSRect(x: (p.x - side / 2).rounded(), y: (p.y - side / 2).rounded(),
                           width: side, height: side)
            let outer = NSBezierPath(rect: r)
            NSColor.white.setFill()
            outer.fill()
            let inner = NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5))
            NSColor.black.setFill()
            inner.fill()
        }
    }

    /// 拖框 / 缩框时跟在框右下角的 "宽 × 高 px" 角标。
    private func drawSizeBadge(for box: CGRect, size: CGSize) {
        let text = "\(Int(size.width.rounded())) × \(Int(size.height.rounded())) px"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let pad = NSSize(width: 5, height: 3)
        let badge = NSSize(width: ceil(size.width) + pad.width * 2, height: ceil(size.height) + pad.height * 2)

        var origin = CGPoint(x: box.maxX + 6, y: box.maxY + 6)
        if origin.x + badge.width > bounds.maxX { origin.x = box.minX - 6 - badge.width }
        if origin.y + badge.height > bounds.maxY { origin.y = box.minY - 6 - badge.height }
        origin.x = max(2, min(origin.x, bounds.maxX - badge.width - 2))
        origin.y = max(2, min(origin.y, bounds.maxY - badge.height - 2))

        let bg = NSBezierPath(roundedRect: NSRect(origin: origin, size: badge), xRadius: 3, yRadius: 3)
        NSColor.black.withAlphaComponent(0.75).setFill()
        bg.fill()
        (text as NSString).draw(at: CGPoint(x: origin.x + pad.width, y: origin.y + pad.height),
                                withAttributes: attrs)
    }

    /// 8 个控制点的顺序（与 `SelectionHandle` 一一对应）。
    private static let marqueeHandles: [SelectionHandle] = [
        .topLeft, .top, .topRight, .left, .right, .bottomLeft, .bottom, .bottomRight
    ]

    private static let marqueeHandleSide: CGFloat = 6

    /// 视图坐标框上 8 个控制点的位置（顺序同 `marqueeHandles`）。
    private static func marqueePoints(in box: CGRect) -> [CGPoint] {
        [
            CGPoint(x: box.minX, y: box.minY),
            CGPoint(x: box.midX, y: box.minY),
            CGPoint(x: box.maxX, y: box.minY),
            CGPoint(x: box.minX, y: box.midY),
            CGPoint(x: box.maxX, y: box.midY),
            CGPoint(x: box.minX, y: box.maxY),
            CGPoint(x: box.midX, y: box.maxY),
            CGPoint(x: box.maxX, y: box.maxY)
        ]
    }

    /// 图像坐标里选区的 8 个控制点（顺序同 `marqueeHandles`）。
    private func marqueeHandlePoints() -> [CGPoint] {
        Self.marqueePoints(in: selectionRect)
    }

    /// 命中选区的哪个控制点。阈值按屏幕点算 → 缩放到任何比例下都"好点"；
    /// 选区很小时按短边收窄，保证中间总留得下一块能拖动的位置
    /// （20×10 像素这种小框，8pt 的命中半径会把整块都盖住，就再也拖不动了）。
    /// 多个点重叠时取最近的那个。
    private func hitSelectionHandle(at p: CGPoint) -> SelectionHandle? {
        guard hasMarqueeSelection else { return nil }
        let points = marqueeHandlePoints()
        let minSidePoints = min(selectionRect.width, selectionRect.height) / displayScale
        let thresholdPoints = min(8.0, max(1.5, minSidePoints / 2 - 0.5))
        let threshold = thresholdPoints * displayScale
        var best: (handle: SelectionHandle, distance: CGFloat)?
        for (i, hp) in points.enumerated() where i < Self.marqueeHandles.count {
            let d = hypot(p.x - hp.x, p.y - hp.y)
            guard d <= threshold else { continue }
            if best == nil || d < best!.distance { best = (Self.marqueeHandles[i], d) }
        }
        return best?.handle
    }

    private func drawHandles(for ann: Annotation) {
        let box = viewRect(fromPixel: ann.boundingBox)
        let pts: [CGPoint]
        switch ann.kind {
        case .arrow(let st, let en), .line(let st, let en):
            pts = [viewPoint(fromPixel: st), viewPoint(fromPixel: en)]
        default:
            pts = [
                CGPoint(x: box.minX, y: box.minY),
                CGPoint(x: box.midX, y: box.minY),
                CGPoint(x: box.maxX, y: box.minY),
                CGPoint(x: box.minX, y: box.midY),
                CGPoint(x: box.maxX, y: box.midY),
                CGPoint(x: box.minX, y: box.maxY),
                CGPoint(x: box.midX, y: box.maxY),
                CGPoint(x: box.maxX, y: box.maxY)
            ]
        }
        NSColor.white.setFill()
        NSColor.systemBlue.setStroke()
        for p in pts {
            let r = NSRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)
            let path = NSBezierPath(rect: r)
            path.lineWidth = 1
            path.fill()
            path.stroke()
        }
    }

    /// 文本框的 8 个控制点：实心蓝色小方块，画在虚线框的四角与四边中点。
    private func drawTextHandles(for ann: Annotation) {
        let box = viewRect(fromPixel: ann.textFrame)
        let pts = [
            CGPoint(x: box.minX, y: box.minY),
            CGPoint(x: box.midX, y: box.minY),
            CGPoint(x: box.maxX, y: box.minY),
            CGPoint(x: box.minX, y: box.midY),
            CGPoint(x: box.maxX, y: box.midY),
            CGPoint(x: box.minX, y: box.maxY),
            CGPoint(x: box.midX, y: box.maxY),
            CGPoint(x: box.maxX, y: box.maxY)
        ]
        let side: CGFloat = 6
        NSColor.systemBlue.setFill()
        NSColor.white.setStroke()
        for p in pts {
            let path = NSBezierPath(rect: NSRect(x: p.x - side / 2, y: p.y - side / 2, width: side, height: side))
            path.lineWidth = 1
            path.fill()
            path.stroke()
        }
    }

    private func handlePoints(for ann: Annotation, box: CGRect) -> [CGPoint] {
        switch ann.kind {
        case .arrow(let s, let e), .line(let s, let e):
            return [s, e]
        default:
            return [
                CGPoint(x: box.minX, y: box.minY),
                CGPoint(x: box.midX, y: box.minY),
                CGPoint(x: box.maxX, y: box.minY),
                CGPoint(x: box.minX, y: box.midY),
                CGPoint(x: box.maxX, y: box.midY),
                CGPoint(x: box.minX, y: box.maxY),
                CGPoint(x: box.midX, y: box.maxY),
                CGPoint(x: box.maxX, y: box.maxY)
            ]
        }
    }

    private func drawDraft(start: CGPoint, end: CGPoint) {
        let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
        let (s, e) = constrain(start: start, end: end, lock: shift)

        switch style.tool {
        case .arrow:
            AnnotationRenderer.draw(
                Annotation(kind: .arrow(start: s, end: e), color: style.color, lineWidth: style.lineWidth),
                in: NSGraphicsContext.current!.cgContext,
                flipped: true
            )
        case .line:
            AnnotationRenderer.draw(
                Annotation(kind: .line(start: s, end: e), color: style.color, lineWidth: style.lineWidth),
                in: NSGraphicsContext.current!.cgContext,
                flipped: true
            )
        case .rect, .roundedRect, .ellipse, .solidRect, .solidRoundedRect, .solidEllipse:
            let rect = CGRect(x: min(s.x, e.x), y: min(s.y, e.y), width: abs(e.x - s.x), height: abs(e.y - s.y))
            let kind: AnnotationKind
            switch style.tool {
            case .rect: kind = .rect(rect: rect, rounded: false)
            case .roundedRect: kind = .rect(rect: rect, rounded: true)
            case .ellipse: kind = .ellipse(rect: rect)
            case .solidRect: kind = .solidRect(rect: rect, rounded: false)
            case .solidRoundedRect: kind = .solidRect(rect: rect, rounded: true)
            default: kind = .solidEllipse(rect: rect)
            }
            AnnotationRenderer.draw(
                Annotation(kind: kind, color: style.color, lineWidth: style.lineWidth),
                in: NSGraphicsContext.current!.cgContext,
                flipped: true
            )
        default:
            break
        }
    }

    private func drawPenDraft() {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.setStrokeColor(style.color.cgColor)
        ctx.setLineWidth(style.lineWidth)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.beginPath()
        if let f = penPoints.first {
            ctx.move(to: f)
            for p in penPoints.dropFirst() {
                ctx.addLine(to: p)
            }
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func constrain(start: CGPoint, end: CGPoint, lock: Bool) -> (CGPoint, CGPoint) {
        guard lock else { return (start, end) }
        let dx = end.x - start.x
        let dy = end.y - start.y
        let angle = atan2(dy, dx)
        let step = Double.pi / 4
        let snapped = (angle / step).rounded() * step
        let len = hypot(dx, dy)
        let e = CGPoint(x: start.x + CGFloat(cos(snapped)) * len, y: start.y + CGFloat(sin(snapped)) * len)
        return (start, e)
    }

    // MARK: - Mouse

    /// 刷错了就右键清掉重来。
    override func rightMouseDown(with event: NSEvent) {
        if eraseBrushActive, hasEraseStrokes {
            onWillMutate?()   // 清空也是一步操作，同样要能退回来
            clearEraseStrokes()
            return
        }
        super.rightMouseDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        guard tab != nil else { return }
        window?.makeFirstResponder(self)
        let p = imagePoint(from: event)

        if eraseBrushActive {
            // 每一笔都先存一个快照 —— 刷错了能原样退回去。
            onWillMutate?()
            currentStroke = EraseStroke(points: [p], radius: eraseBrushDiameter / 2)
            isPaintingStroke = true
            needsDisplay = true
            return
        }

        // Double-click existing text to re-edit
        if event.clickCount == 2 {
            if let hit = annotation(at: p), case .text = hit.kind {
                selectedAnnotation = hit
                onRequestTextEdit?(hit)
                return
            }
        }

        if style.tool == .view {
            return
        }

        if style.tool == .select {
            // 0) 选区自己的 8 个控制点：先把"要处理的区域"精确调好，再谈复制 / 剪切。
            if let handle = hitSelectionHandle(at: p) {
                isResizingSelection = true
                selectionActiveHandle = handle
                selectionResizeStart = selectionRect
                return
            }
            // 1) Resize selected annotation via handles
            if selectedAnnotation != nil, let handle = hitHandle(at: p) {
                // 缩放也是一步可撤销的操作，落手前先压快照。
                pushUndo()
                isResizing = true
                activeHandle = handle
                dragStart = p
                if let ann = selectedAnnotation, case .text(_, _, _, let fontSize, _, _) = ann.kind {
                    textResizeStart = (ann.textFrame, fontSize)
                } else {
                    textResizeStart = nil
                }
                return
            }
            // 2) Drag existing annotation / pasted image (priority over selection frame)
            if let hit = annotation(at: p) {
                selectedAnnotation = hit
                beginAnnotationDrag(hit, at: p)
                return
            }
            // 3) Inside an active rubber-band selection → lift on drag (cut + move)
            if selectionRect.width > 2, selectionRect.height > 2, selectionRect.contains(p) {
                pendingLiftPoint = p
                return
            }
            // 4) Click blank → commit any floating paste, then start a new rubber band
            commitSelectedPasteIfAny()
            selectedAnnotation = nil
            clearSelection()
            selectionStart = p
            selectionEnd = p
            isDragging = true
            return
        }

        if style.tool == .text {
            // Clicking existing text re-opens the editor; otherwise insert new text.
            if let hit = annotation(at: p), case .text = hit.kind {
                selectedAnnotation = hit
                onRequestTextEdit?(hit)
                return
            }
            onRequestTextInsert?(p)
            return
        }

        if style.tool == .number {
            pushUndo()
            let ann = Annotation(kind: .number(center: p, value: style.numberValue), color: style.color, lineWidth: style.lineWidth)
            tab?.annotations.append(ann)
            tab?.markUnsaved()
            selectedAnnotation = ann
            onAnnotationsChanged?()
            needsDisplay = true
            // One stamp, then move it.
            onRequestToolSwitch?(.select)
            return
        }

        // Drawing tools — one stroke creates one shape, then switch to select for moving.
        pushUndo()
        dragStart = p
        dragEnd = p
        isDragging = true
        penPoints = [p]
        selectedAnnotation = nil
        needsDisplay = true
    }

    private func beginAnnotationDrag(_ ann: Annotation, at p: CGPoint) {
        draggedAnnotation = ann
        draggedStartKind = ann.kind
        annotationDragStart = p
        pushUndo()
        isDragging = true
    }

    /// Convert the current selection into a floating pasted layer and start dragging it.
    ///
    /// 默认是**剪切移动**（原位置刷白烘焙进底图，⌘Z 一起退回）；
    /// 按住 ⌥ 拖动则是**复制移动** —— 原位置的像素和标注都原样留着。
    /// - Parameter copying: true = 复制（保留原位），false = 剪切（原位刷白）。
    private func beginFloatingSelectionMove(at p: CGPoint, copying: Bool) {
        let rect = selectionRect.integral
        guard let tab = tab,
              rect.width > 2, rect.height > 2,
              let region = tab.renderRegion(rect) else { return }

        onWillMutate?()
        let origin = rect.origin
        let size = CGSize(width: region.width, height: region.height)

        if !copying {
            // Destructive cut: fill the original position with white straight into
            // the base bitmap. Vector shapes fully inside the selection were already
            // captured into the floating layer — drop them so they don't reappear
            // once the layer moves away.
            tab.annotations.removeAll { rect.contains($0.boundingBox) }
            if let filled = Self.bakedWhiteFill(in: rect, of: tab.baseImage) {
                tab.baseImage = filled
            }
        }

        let ann = Annotation(
            kind: .pastedImage(origin: origin, size: size, image: region),
            color: style.color,
            lineWidth: style.lineWidth
        )
        tab.annotations.append(ann)
        tab.markUnsaved()

        // 先标成"拖动中"：clearSelection 会顺手把光标还原成箭头，
        // 拖动途中那样看着像"没抓住"，这里要保住四向移动光标。
        isDragging = true
        clearSelection()
        selectedAnnotation = ann
        draggedAnnotation = ann
        draggedStartKind = ann.kind
        annotationDragStart = p
        onAnnotationsChanged?()
        onTransientMessage?(copying
            ? "已复制选区为浮动图层：拖动放置，松手后还能拖控制点改大小"
            : "已剪切选区为浮动图层：原位置已清空，拖动放置，松手后还能拖控制点改大小")
        needsDisplay = true
    }

    /// Copy of `image` with `rect` (top-left origin, image-pixel coords) filled
    /// solid white — the destructive half of a cut-move.
    private static func bakedWhiteFill(in rect: CGRect, of image: CGImage) -> CGImage? {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let clamped = rect.integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard clamped.width >= 1, clamped.height >= 1,
              let ctx = CGContext(
                  data: nil, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        // Annotation coords are top-left origin; CG context is bottom-left → flip Y.
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: clamped.minX, y: h - clamped.maxY, width: clamped.width, height: clamped.height))
        return ctx.makeImage()
    }

    /// Bake a selected pasted image into the base bitmap so it can no longer be dragged.
    /// Called when the user clicks empty space after placing/moving a paste.
    func commitSelectedPasteIfAny() {
        guard let tab = tab,
              let ann = selectedAnnotation,
              case .pastedImage(let origin, let size, let image) = ann.kind else { return }

        onWillMutate?()
        let w = CGFloat(tab.baseImage.width)
        let h = CGFloat(tab.baseImage.height)
        guard let ctx = CGContext(
            data: nil, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        // Draw in unflipped CG space (origin bottom-left). CGContext.draw after a
        // y-flip would invert the bitmap — convert top-left coords instead.
        ctx.interpolationQuality = .high
        ctx.draw(tab.baseImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        let rect = CGRect(origin: origin, size: size).integral
        let cgRect = CGRect(
            x: rect.minX,
            y: h - rect.minY - rect.height,
            width: rect.width,
            height: rect.height
        )
        // 走统一入口：1:1 时最近邻，避免四周多出一圈亮线。
        AnnotationRenderer.drawPastedImage(image, in: cgRect, ctx: ctx, flipped: false)

        if let newBase = ctx.makeImage() {
            tab.baseImage = newBase
        }
        tab.annotations.removeAll { $0.id == ann.id }
        selectedAnnotation = nil
        tab.markUnsaved()
        onAnnotationsChanged?()
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard tab != nil else { return }
        let p = imagePoint(from: event)

        if eraseBrushActive {
            appendErasePoint(p)
            return
        }

        if style.tool == .view { return }

        if style.tool == .select {
            if isResizingSelection {
                resizeSelection(to: p)
                return
            }
            if isResizing, selectedAnnotation != nil {
                resizeSelected(to: p)
                needsDisplay = true
                return
            }
            if let ann = draggedAnnotation, let startKind = draggedStartKind {
                let delta = CGPoint(x: p.x - annotationDragStart.x, y: p.y - annotationDragStart.y)
                ann.kind = Self.translated(startKind, by: delta)
                tab?.markUnsaved()
                needsDisplay = true
                return
            }
            if let pending = pendingLiftPoint {
                // Real drag inside the selection lifts the pixels (cut-move);
                // with ⌥ held it duplicates instead (copy-move).
                if hypot(p.x - pending.x, p.y - pending.y) > 4 {
                    // ⌥ 拖动 = 复制（原位置保留），否则是剪切。
                    let copying = event.modifierFlags.contains(.option)
                    pendingLiftPoint = nil
                    beginFloatingSelectionMove(at: pending, copying: copying)
                }
                return
            }
            if let s = selectionStart {
                selectionEnd = p
                var rect = Self.pixelAligned(CGRect(
                    x: min(s.x, p.x), y: min(s.y, p.y),
                    width: abs(p.x - s.x), height: abs(p.y - s.y)
                ))
                // 从画布留白处起手 / 拖出画面时，选区夹回图片范围内。
                if let tab {
                    let clipped = rect.intersection(CGRect(origin: .zero, size: tab.pixelSize))
                    if clipped.width >= 1, clipped.height >= 1 { rect = clipped }
                }
                selectionRect = rect
                onSelectionChanged?(rect)
                needsDisplay = true
            }
            return
        }

        dragEnd = p
        if style.tool == .pen {
            penPoints.append(p)
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard tab != nil else { return }
        let p = imagePoint(from: event)

        if eraseBrushActive {
            // 单击也要留一个圆点，所以直接把当前这一笔收下
            if let stroke = currentStroke { eraseStrokes.append(stroke) }
            resetEraseStrokeInProgress()
            needsDisplay = true
            return
        }

        defer {
            isDragging = false
            isResizing = false
            isResizingSelection = false
            isMovingSelection = false
            draggedAnnotation = nil
            draggedStartKind = nil
            textResizeStart = nil
            // 松手后鼠标可能已经离开控制点：按当前位置把光标改回去。
            if style.tool == .select, !eraseBrushActive {
                updateHoverCursor(at: imagePoint(from: event))
            }
        }

        if style.tool == .view { return }

        if style.tool == .select {
            pendingLiftPoint = nil
            // Selection stays for copy/mosaic; floating lift already cleared it.
            return
        }

        guard let start = dragStart else { return }
        dragStart = nil
        let end = dragEnd ?? p
        let shift = event.modifierFlags.contains(.shift)
        let (s, e) = constrain(start: start, end: end, lock: shift)

        if style.tool == .pen {
            guard penPoints.count > 1 else { penPoints = []; needsDisplay = true; return }
            let ann = Annotation(kind: .pen(points: penPoints), color: style.color, lineWidth: style.lineWidth)
            tab?.annotations.append(ann)
            tab?.markUnsaved()
            penPoints = []
            selectedAnnotation = ann
            onAnnotationsChanged?()
            needsDisplay = true
            onRequestToolSwitch?(.select)
            return
        }

        let dx = abs(e.x - s.x)
        let dy = abs(e.y - s.y)
        if dx < 2 && dy < 2 {
            needsDisplay = true
            return
        }

        let rect = CGRect(x: min(s.x, e.x), y: min(s.y, e.y), width: dx, height: dy)
        let kind: AnnotationKind
        switch style.tool {
        case .arrow: kind = .arrow(start: s, end: e)
        case .line: kind = .line(start: s, end: e)
        case .rect: kind = .rect(rect: rect, rounded: false)
        case .roundedRect: kind = .rect(rect: rect, rounded: true)
        case .ellipse: kind = .ellipse(rect: rect)
        case .solidRect: kind = .solidRect(rect: rect, rounded: false)
        case .solidRoundedRect: kind = .solidRect(rect: rect, rounded: true)
        case .solidEllipse: kind = .solidEllipse(rect: rect)
        default:
            needsDisplay = true
            return
        }

        let ann = Annotation(kind: kind, color: style.color, lineWidth: style.lineWidth)
        tab?.annotations.append(ann)
        tab?.markUnsaved()
        selectedAnnotation = ann
        onAnnotationsChanged?()
        needsDisplay = true
        // One stroke = one shape; remaining gestures move/resize it.
        onRequestToolSwitch?(.select)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHoverCursor(at: imagePoint(from: event))
    }

    /// 鼠标悬停时的光标：选区 / 浮动图层 / 标注的控制点 → 缩放箭头；
    /// 框内 → 四向移动十字；其它位置 → 还原系统箭头。
    ///
    /// 判定顺序和 `mouseDown` 保持一致，光标才不会"骗人"：
    /// 看到斜箭头按下去，真的就是在缩放。
    private func updateHoverCursor(at p: CGPoint) {
        guard !eraseBrushActive, style.tool == .select else {
            restoreHoverCursor()
            return
        }

        // 1) 选区的 8 个控制点
        if let handle = hitSelectionHandle(at: p) {
            Self.cursor(forTextHandle: handle).set()
            hoverCursorActive = true
            return
        }
        // 2) 选中标注的控制点（优先于"选区内部"：两者重叠时按下真正生效的是前者）
        if let ann = selectedAnnotation, let handle = hitHandle(at: p) {
            switch ann.kind {
            case .arrow, .line:
                NSCursor.crosshair.set()
            default:
                Self.cursor(forTextHandle: handle).set()
            }
            hoverCursorActive = true
            return
        }
        // 3) 选区内部：拖动 = 剪切 / ⌥ 复制，松手后成浮动图层
        if hasMarqueeSelection, selectionRect.insetBy(dx: -1, dy: -1).contains(p) {
            CustomCursor.move.set()
            hoverCursorActive = true
            return
        }
        // 4) 选中标注内部：移动
        if let ann = selectedAnnotation, ann.contains(p) {
            CustomCursor.move.set()
            hoverCursorActive = true
            return
        }
        restoreHoverCursor()
    }

    /// 把之前换过的光标还原（选区 / 选中消失而鼠标没动时尤其需要）。
    private func restoreHoverCursor() {
        guard hoverCursorActive else { return }
        hoverCursorActive = false
        // 擦除刷有自己的十字光标（cursor rect），别把它顶掉。
        if !eraseBrushActive { NSCursor.arrow.set() }
    }

    /// 当前光标是不是被我们换成专用形状了。
    private var hoverCursorActive = false

    static func cursor(forTextHandle handle: SelectionHandle) -> NSCursor {
        switch handle {
        case .topLeft, .bottomRight: return CustomCursor.resizeTopLeftBottomRight
        case .topRight, .bottomLeft: return CustomCursor.resizeTopRightBottomLeft
        case .left, .right: return .resizeLeftRight
        case .top, .bottom: return .resizeUpDown
        default: return .arrow
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117 { // Delete / forward delete
            deleteSelected()
            return
        }
        if event.keyCode == 53 { // Esc
            commitSelectedPasteIfAny()
            selectedAnnotation = nil
            clearSelection()
            return
        }
        // Enter / Return on selected text opens the editor
        if event.keyCode == 36 || event.keyCode == 76 {
            if let ann = selectedAnnotation, case .text = ann.kind {
                onRequestTextEdit?(ann)
                return
            }
        }
        super.keyDown(with: event)
    }

    override func mouseEntered(with event: NSEvent) {}
    override func mouseExited(with event: NSEvent) {
        restoreHoverCursor()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        let options: NSTrackingArea.Options = [.mouseMoved, .activeInKeyWindow, .inVisibleRect]
        addTrackingArea(NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil))
    }

    // MARK: - Helpers

    private func annotation(at point: CGPoint) -> Annotation? {
        guard let tab else { return nil }
        for ann in tab.annotations.reversed() where ann.contains(point) {
            return ann
        }
        return nil
    }

    private func hitHandle(at point: CGPoint) -> SelectionHandle? {
        guard let ann = selectedAnnotation else { return nil }
        let box = ann.boundingBox
        let pts = handlePoints(for: ann, box: box)
        // 箭头 / 直线只有两端两个点，用固定的 8pt 命中半径。
        let pointThreshold = 8.0 * displayScale
        if case .arrow = ann.kind {
            if hypot(point.x - pts[0].x, point.y - pts[0].y) < pointThreshold { return .start }
            if hypot(point.x - pts[1].x, point.y - pts[1].y) < pointThreshold { return .end }
            return nil
        }
        if case .line = ann.kind {
            if hypot(point.x - pts[0].x, point.y - pts[0].y) < pointThreshold { return .start }
            if hypot(point.x - pts[1].x, point.y - pts[1].y) < pointThreshold { return .end }
            return nil
        }
        // 小图层（比如 20×10）的 8 个点会互相盖住：命中半径按短边收窄，
        // 并**取最近的那个点** —— 否则拖右下角会先命中右边中点，只改宽不改高。
        let minSidePoints = min(box.width, box.height) / displayScale
        let thresholdPoints = min(8.0, max(2.0, minSidePoints / 2 - 0.5))
        let threshold = thresholdPoints * displayScale
        let handles: [SelectionHandle] = [.topLeft, .top, .topRight, .left, .right, .bottomLeft, .bottom, .bottomRight]
        var best: (handle: SelectionHandle, distance: CGFloat)?
        for (i, p) in pts.enumerated() where i < handles.count {
            let d = hypot(point.x - p.x, point.y - p.y)
            guard d <= threshold else { continue }
            if best == nil || d < best!.distance { best = (handles[i], d) }
        }
        return best?.handle
    }

    /// 选区边界对齐整数像素（框选 / 缩框都走这里）。
    /// 状态栏的 "W × H" 于是就等于真正会被复制 / 剪切的像素数，
    /// 也不会因为半个像素的落点让贴图重采样。
    private static func pixelAligned(_ rect: CGRect) -> CGRect {
        let minX = rect.minX.rounded()
        let minY = rect.minY.rounded()
        let maxX = rect.maxX.rounded()
        let maxY = rect.maxY.rounded()
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    /// 拖动选区的控制点：只动被拖的边 / 角，并且不越出图像边界。
    /// 选区本身不是文档内容，所以这里**不压撤销快照**（它只决定下一步处理哪一块）。
    private func resizeSelection(to point: CGPoint) {
        var r = BoxResize.resized(selectionResizeStart, handle: selectionActiveHandle,
                                  pointer: point, minSize: CGSize(width: 2, height: 2))
        if let tab {
            let bounds = CGRect(origin: .zero, size: tab.pixelSize)
            let clipped = r.intersection(bounds)
            if clipped.width >= 2, clipped.height >= 2 { r = clipped }
        }
        selectionRect = Self.pixelAligned(r)
        onSelectionChanged?(selectionRect)
        needsDisplay = true
    }

    private func resizeSelected(to point: CGPoint) {
        guard let ann = selectedAnnotation else { return }
        switch ann.kind {
        case .arrow(var s, var e):
            if activeHandle == .start { s = point } else { e = point }
            ann.kind = .arrow(start: s, end: e)
        case .line(var s, var e):
            if activeHandle == .start { s = point } else { e = point }
            ann.kind = .line(start: s, end: e)
        case .rect(let r, let rounded):
            ann.kind = .rect(rect: applyResize(r, to: point), rounded: rounded)
        case .ellipse(let r):
            ann.kind = .ellipse(rect: applyResize(r, to: point))
        case .solidRect(let r, let rounded):
            ann.kind = .solidRect(rect: applyResize(r, to: point), rounded: rounded)
        case .solidEllipse(let r):
            ann.kind = .solidEllipse(rect: applyResize(r, to: point))
        case .pastedImage(let origin, let size, let image):
            // 浮动图层（从选区剪 / 复制来的）：和选区同一套规则，最小 8×8，
            // 拖过头不翻面 —— 20×10 拖成 25×15 这种精确改尺寸是它的主要用途。
            // 边与边都落在整数像素上（尺寸 = 25×15 而不是 24.7×15.2），
            // 这样内容不需要重新采样，也不会在周围出现细亮线。
            let r = BoxResize.resized(CGRect(origin: origin, size: size), handle: activeHandle,
                                      pointer: point, minSize: CGSize(width: 8, height: 8)).integral
            ann.kind = .pastedImage(origin: r.origin, size: r.size, image: image)
        case .text(let origin, let box, let content, let fontSize, let bold, let background):
            let start = textResizeStart ?? (CGRect(origin: origin, size: box), fontSize)
            var newBox: CGRect
            var newFontSize = fontSize
            switch activeHandle {
            case .topLeft, .topRight, .bottomLeft, .bottomRight:
                // 直角：对面的角不动，框和字号一起等比缩放。
                let opposite = CGPoint(
                    x: (activeHandle == .topLeft || activeHandle == .bottomLeft) ? start.0.maxX : start.0.minX,
                    y: (activeHandle == .topLeft || activeHandle == .topRight) ? start.0.maxY : start.0.minY
                )
                let result = TextBoxResize.scaleCorner(
                    startBox: start.0, startFontSize: start.1, opposite: opposite, pointer: point
                )
                newBox = result.box
                newFontSize = result.fontSize
            case .left, .right, .top, .bottom:
                // 边中点：只改宽（文字自动重新换行）或只改高。
                newBox = TextBoxResize.resizeEdge(startBox: start.0, handle: activeHandle, pointer: point)
            default:
                return
            }
            ann.kind = .text(origin: newBox.origin, size: newBox.size, content: content,
                             fontSize: newFontSize, bold: bold, backgroundColor: background)
        default:
            break
        }
        tab?.markUnsaved()
        onAnnotationsChanged?()
    }

    private func applyResize(_ rect: CGRect, to point: CGPoint) -> CGRect {
        var r = rect.standardized
        switch activeHandle {
        case .topLeft: r = CGRect(x: point.x, y: point.y, width: r.maxX - point.x, height: r.maxY - point.y)
        case .top: r = CGRect(x: r.minX, y: point.y, width: r.width, height: r.maxY - point.y)
        case .topRight: r = CGRect(x: r.minX, y: point.y, width: point.x - r.minX, height: r.maxY - point.y)
        case .left: r = CGRect(x: point.x, y: r.minY, width: r.maxX - point.x, height: r.height)
        case .right: r = CGRect(x: r.minX, y: r.minY, width: point.x - r.minX, height: r.height)
        case .bottomLeft: r = CGRect(x: point.x, y: r.minY, width: r.maxX - point.x, height: point.y - r.minY)
        case .bottom: r = CGRect(x: r.minX, y: r.minY, width: r.width, height: point.y - r.minY)
        case .bottomRight: r = CGRect(x: r.minX, y: r.minY, width: point.x - r.minX, height: point.y - r.minY)
        default: break
        }
        return r
    }

    /// 平移一个标注形状。纯函数 —— 拖动时每帧都从**起始形状**重算，
    /// 不会因为逐帧取整（图层落点必须对齐整数像素）而越拖越偏。
    private static func translated(_ kind: AnnotationKind, by delta: CGPoint) -> AnnotationKind {
        switch kind {
        case .arrow(let s, let e):
            return .arrow(start: CGPoint(x: s.x + delta.x, y: s.y + delta.y),
                          end: CGPoint(x: e.x + delta.x, y: e.y + delta.y))
        case .line(let s, let e):
            return .line(start: CGPoint(x: s.x + delta.x, y: s.y + delta.y),
                         end: CGPoint(x: e.x + delta.x, y: e.y + delta.y))
        case .pen(let points):
            return .pen(points: points.map { CGPoint(x: $0.x + delta.x, y: $0.y + delta.y) })
        case .rect(let r, let rounded):
            return .rect(rect: r.offsetBy(dx: delta.x, dy: delta.y), rounded: rounded)
        case .ellipse(let r):
            return .ellipse(rect: r.offsetBy(dx: delta.x, dy: delta.y))
        case .solidRect(let r, let rounded):
            return .solidRect(rect: r.offsetBy(dx: delta.x, dy: delta.y), rounded: rounded)
        case .solidEllipse(let r):
            return .solidEllipse(rect: r.offsetBy(dx: delta.x, dy: delta.y))
        case .text(let o, let box, let c, let fs, let b, let bg):
            return .text(origin: CGPoint(x: o.x + delta.x, y: o.y + delta.y),
                         size: box, content: c, fontSize: fs, bold: b, backgroundColor: bg)
        case .number(let c, let v):
            return .number(center: CGPoint(x: c.x + delta.x, y: c.y + delta.y), value: v)
        case .pastedImage(let o, let s, let img):
            // 图层位置对齐到整数像素：带小数的落点会让整块图重新采样，
            // 四周出现一圈更亮的细线（应用内复制粘贴时最明显）。
            let origin = CGPoint(x: (o.x + delta.x).rounded(), y: (o.y + delta.y).rounded())
            return .pastedImage(origin: origin, size: s, image: img)
        case .mosaic(let r, let cell, let snap):
            return .mosaic(rect: r.offsetBy(dx: delta.x, dy: delta.y), cellSize: cell, snapshot: snap)
        }
    }

    private func pushUndo() {
        onWillMutate?()
    }

    var onWillMutate: (() -> Void)?

    func deleteSelected() {
        guard let tab, let ann = selectedAnnotation else { return }
        onWillMutate?()
        tab.annotations.removeAll { $0.id == ann.id }
        selectedAnnotation = nil
        tab.markUnsaved()
        onAnnotationsChanged?()
        needsDisplay = true
    }

    // MARK: - Public ops used by editor VC

    func applyMosaicToSelection() {
        guard let tab, selectionRect.width > 2, selectionRect.height > 2 else { return }
        onWillMutate?()
        // Render current content and pixelate selection
        let rect = selectionRect.integral
        guard let region = tab.renderRegion(rect) else { return }
        let cell = max(style.mosaicCell, 2)
        let pixelated = pixelate(region, cell: cell)
        // Bake into the base image immediately — mosaic is a redaction, not a movable layer.
        bake(snapshot: pixelated, in: rect, crisp: true, into: &tab.baseImage)
        finishPixelEdit(on: tab)
    }

    /// 把刷子涂过的地方渲染成与底图同尺寸的单通道遮罩：255 = 擦除，0 = 保留。
    ///
    /// 云端 API 要求遮罩图和输入图分辨率一致，所以这里按底图的像素尺寸作画
    /// （画布上看到的半透明红只是预览，不是最终遮罩）。
    func renderEraseMask() -> [UInt8]? {
        guard let tab, hasEraseStrokes else { return nil }
        let width = tab.baseImage.width
        let height = tab.baseImage.height
        guard width > 0, height > 0 else { return nil }

        var mask = [UInt8](repeating: 0, count: width * height)
        let strokes = eraseStrokes + (currentStroke.map { [$0] } ?? [])

        let drawn = mask.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }

            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            for stroke in strokes {
                guard let first = stroke.points.first else { continue }
                ctx.setLineWidth(stroke.radius * 2)
                // 遮罩位图是 CG 的左下原点，涂抹点是图像的左上原点，y 要翻过来。
                if stroke.points.count == 1 {
                    ctx.fillEllipse(in: CGRect(x: first.x - stroke.radius,
                                               y: CGFloat(height) - first.y - stroke.radius,
                                               width: stroke.radius * 2,
                                               height: stroke.radius * 2))
                } else {
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: first.x, y: CGFloat(height) - first.y))
                    for point in stroke.points.dropFirst() {
                        ctx.addLine(to: CGPoint(x: point.x, y: CGFloat(height) - point.y))
                    }
                    ctx.strokePath()
                }
            }
            return true
        }
        return drawn ? mask : nil
    }

    /// 魔法消除：把选区交给火山引擎做云端擦除重建。
    ///
    /// 两种选法二选一，刷子优先 —— 那是用户一笔一笔涂出来的，意图最明确；
    /// 没有涂抹痕迹时退回矩形选区。跟马赛克一样是"直接改像素"，收尾走同一套。
    ///
    /// - Parameter onStage: 阶段文案，已切回主线程。
    func applyCloudEraseToSelection(
        apiKey: String,
        onStage: @escaping (String) -> Void,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        guard let targetTab = tab, let patch = targetTab.renderComposite() else {
            completion(.failure(MediaKitClient.Error.encodeFailed))
            return
        }

        let mask = renderEraseMask()
        let rect = selectionRect
        let hasRect = rect.width > 2 && rect.height > 2
        guard mask != nil || hasRect else {
            completion(.failure(VolcEraseService.EraseError.noSelection))
            return
        }

        let reportStage: (VolcEraseService.Stage) -> Void = { stage in
            DispatchQueue.main.async { onStage(stage.rawValue) }
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let result: CGImage
                if let mask {
                    result = try VolcEraseService.eraseMask(
                        in: patch, mask: mask, apiKey: apiKey, onStage: reportStage)
                } else {
                    result = try VolcEraseService.eraseRect(
                        in: patch, region: rect, apiKey: apiKey, onStage: reportStage)
                }
                DispatchQueue.main.async {
                    // 云端往返期间用户可能换了页签，别把结果贴到别人身上。
                    guard let self, let liveTab = self.tab, liveTab === targetTab else {
                        completion(.failure(MediaKitClient.Error.encodeFailed))
                        return
                    }
                    self.onWillMutate?()
                    liveTab.baseImage = result
                    self.clearEraseStrokes()
                    self.finishPixelEdit(on: liveTab)
                    completion(.success("选区已用云端模型擦除并重建背景"))
                }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    // MARK: - 提取内容（OCR）与 提取矢量图（云端抠图）的作用对象

    /// 「提取」类操作当前作用在什么上 —— 决定送出去的是哪一块像素。
    enum ExtractionScope: Equatable {
        /// 有浮动图层处于激活选中态：只认**这个图层自己的像素**，
        /// 不含它下面那一层（底图 / 别的图层）。
        case floatingLayer
        /// 橡皮筋框选：认框内的画面。
        case selection
        /// 什么都没选：整张图。
        case wholeImage

        /// 给用户的一句说明（进度浮层 / 结果提示用）。
        var label: String {
            switch self {
            case .floatingLayer: return "激活选中的浮动图层"
            case .selection: return "框选区域"
            case .wholeImage: return "整张图片"
            }
        }
    }

    /// 提取源的选择规则 —— 优先级：**激活选中的浮动图层 → 橡皮筋选区 → 整张图**。
    ///
    /// 单独抽成纯函数是为了能离屏验证：真跑一遍"选中浮动图层"要造鼠标事件，
    /// 而这条优先级本身就是最容易改错的地方（用户明确要求"有浮动块被选中时
    /// 只认那一块，不含它下面那一层"）。`ExtractionScopeCheck` 会遍历四种组合。
    static func extractionScope(floatingLayerSelected: Bool, rubberBandActive: Bool) -> ExtractionScope {
        if floatingLayerSelected { return .floatingLayer }
        if rubberBandActive { return .selection }
        return .wholeImage
    }

    /// 当前激活选中的浮动图层 —— 只有带自己像素的粘贴 / 抠图图层算数
    /// （形状、文字、序号是画上去的标注，没有独立像素）。
    private var selectedFloatingLayer: Annotation? {
        guard let ann = selectedAnnotation, case .pastedImage = ann.kind else { return nil }
        return ann
    }

    /// 当前生效的提取范围。
    var currentExtractionScope: ExtractionScope {
        Self.extractionScope(floatingLayerSelected: selectedFloatingLayer != nil,
                             rubberBandActive: selectionRect.width > 2 && selectionRect.height > 2)
    }

    /// 提取内容（OCR）要识别的图。
    ///
    /// 浮动图层走它自己的像素，透明底先垫成白底 —— 直接把透明 PNG 丢给识别模型，
    /// 透明区常被判成黑色块，文字就糊了。
    func contentExtractionImage() -> (image: CGImage, scope: ExtractionScope)? {
        guard let tab else { return nil }

        switch currentExtractionScope {
        case .floatingLayer:
            guard let ann = selectedFloatingLayer,
                  case .pastedImage(_, _, let layerImage) = ann.kind else { return nil }
            return (Self.flattenedOnWhite(layerImage) ?? layerImage, .floatingLayer)

        case .selection:
            guard let region = tab.renderRegion(selectionRect) else { return nil }
            return (region, .selection)

        case .wholeImage:
            guard let full = tab.renderComposite() else { return nil }
            return (full, .wholeImage)
        }
    }

    /// 抠图要上送的图 + 其中的目标区域 + **这张图左上角在画布坐标里的位置**。
    ///
    /// 与 OCR 的取图策略不同：抠图需要选区周围一圈上下文帮模型认清主体边缘，
    /// 所以框选时上送整张合成图 + 选区坐标；只有"选中的浮动图层"这一种情况
    /// 上送图层自身像素 —— 它本来就只有自己那一块，下面是别的层。
    /// 返回的 `anchor` 供结果落图层时把坐标平移回画布（否则会落到画布左上角）。
    func subjectExtractionPatch() -> (patch: CGImage, region: CGRect, anchor: CGPoint, scope: ExtractionScope)? {
        guard let tab else { return nil }

        switch currentExtractionScope {
        case .floatingLayer:
            guard let ann = selectedFloatingLayer,
                  case .pastedImage(let origin, let size, let layerImage) = ann.kind else { return nil }
            return (layerImage,
                    CGRect(x: 0, y: 0, width: size.width, height: size.height),
                    origin,
                    .floatingLayer)

        case .selection:
            guard let full = tab.renderComposite() else { return nil }
            return (full, selectionRect, .zero, .selection)

        case .wholeImage:
            // 整图没有"要抠的主体"可言 —— 交给调用方提示用户先框选。
            return nil
        }
    }

    /// 抠图的目标区域（画布坐标）。没有任何可抠目标时返回 nil —— 调用方据此弹提示。
    /// 优先级与 `subjectExtractionPatch()` 一致：选中的浮动图层优先于橡皮筋选区。
    func subjectRegion() -> CGRect? {
        if let ann = selectedFloatingLayer { return ann.boundingBox }
        if selectionRect.width >= 2, selectionRect.height >= 2 { return selectionRect }
        return nil
    }

    /// 把带 alpha 的图垫到白底上，得到不透明图。
    static func flattenedOnWhite(_ image: CGImage) -> CGImage? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0,
              let ctx = CGContext(
                  data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { return nil }
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
        return ctx.makeImage()
    }

    /// 提取矢量图：把选区（或选中的浮动图层）交给火山引擎抠图，结果**落成透明底浮动图层**。
    ///
    /// 与马赛克 / 魔法消除不同 —— 它不改底图像素，而是新增一个可拖动、可缩放的图层，
    /// 落图层前压一次撤销快照（一步撤销即可移除）。
    ///
    /// - Parameters:
    ///   - cancel: UI 点「取消」时掐掉正在跑的请求。
    ///   - onStage: 阶段文案，已切回主线程。
    func extractSubjectFromSelection(
        apiKey: String,
        cancel: MediaKitClient.CancelToken,
        onStage: @escaping (String) -> Void,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        guard let targetTab = tab, let source = subjectExtractionPatch() else {
            completion(.failure(VolcMattingService.MattingError.noSelection))
            return
        }

        let reportStage: (VolcMattingService.Stage) -> Void = { stage in
            DispatchQueue.main.async { onStage(stage.rawValue) }
        }

        let canvasSize = targetTab.pixelSize
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let subject = try VolcMattingService.extractSubject(
                    in: source.patch, region: source.region, anchor: source.anchor,
                    canvasSize: canvasSize, apiKey: apiKey,
                    cancel: cancel, onStage: reportStage
                )
                DispatchQueue.main.async {
                    // 云端往返期间用户可能换了页签，别把结果贴到别人身上。
                    guard let self, let liveTab = self.tab, liveTab === targetTab else {
                        completion(.failure(VolcMattingService.MattingError.targetChanged))
                        return
                    }
                    // 新图层是一步可撤销的操作，落笔前先压快照。
                    self.onWillMutate?()
                    let ann = Annotation(
                        kind: .pastedImage(origin: CGPoint(x: subject.origin.x.rounded(),
                                                          y: subject.origin.y.rounded()),
                                           size: subject.size,
                                           image: subject.image),
                        color: self.style.color,
                        lineWidth: self.style.lineWidth
                    )
                    liveTab.annotations.append(ann)
                    liveTab.markUnsaved()
                    self.clearSelection()
                    self.selectedAnnotation = ann
                    self.onAnnotationsChanged?()
                    self.needsDisplay = true
                    // 新图层要能立刻拖动 / 缩放，所以停在「框选」工具上。
                    self.onRequestToolSwitch?(.select)
                    let label = VolcMattingService.sceneLabel(subject.scene)
                    completion(.success(
                        "已抠出主体（\(label)场景）\(Int(subject.size.width)) × \(Int(subject.size.height)) 像素，已选中并\(Self.placementText(subject.offset))，可拖动 / 缩放"
                    ))
                }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }


    // MARK: - 查看模式：把编辑「定版」

    /// 「查看」模式下把画布上的编辑一次性定版：所有浮动元素（粘贴 / 抠出来的图层、
    /// 形状、画笔、文本、序号、马赛克）烙进底图，`annotations` 随之清空 ——
    /// 之后画布上就是"成品"，没有可再拖动 / 缩放的东西了。
    ///
    /// **顺序很重要**：先把当前的撤销快照压进去，再烘焙。这样"定版"本身也是一步操作，
    /// `⌘Z` 能把整套浮动元素原样还回来（不然定版就成了不可逆的破坏性动作）。
    ///
    /// - Returns: 真的定了版才返回 true（没有浮动元素时什么都不做，
    ///   免得往撤销栈里塞一个空快照）。
    @discardableResult
    func flattenEditsForViewMode() -> Bool {
        guard let tab, !tab.annotations.isEmpty, let flattened = tab.renderComposite() else {
            return false
        }
        onWillMutate?()          // 定版前的快照 —— 必须早于改 baseImage
        tab.baseImage = flattened
        tab.annotations.removeAll()
        selectedAnnotation = nil
        clearSelection()
        tab.markUnsaved()
        onAnnotationsChanged?()
        needsDisplay = true
        return true
    }

    /// 把"错开多少"翻译成一句人话（状态栏反馈用）。
    private static func placementText(_ offset: CGPoint) -> String {
        let dx = Int(offset.x.rounded())
        let dy = Int(offset.y.rounded())
        guard dx != 0 || dy != 0 else { return "原地摆放（主体比画布还大）" }
        var direction = ""
        direction += dy < 0 ? "上" : (dy > 0 ? "下" : "")
        direction += dx < 0 ? "左" : (dx > 0 ? "右" : "")
        let amount = dx == 0 || dy == 0 ? "\(max(abs(dx), abs(dy)))" : "\(abs(dx)) × \(abs(dy))"
        return "往\(direction)错开 \(amount) 像素摆放"
    }

    /// 直接改像素的操作（马赛克 / 魔法消除）收尾动作一致：落盘标记 + 收选区 + 重绘。
    private func finishPixelEdit(on tab: EditorTab) {
        tab.markUnsaved()
        clearSelection()
        selectedAnnotation = nil
        onAnnotationsChanged?()
        needsDisplay = true
    }

    /// Copy the base bitmap, hand the fresh context to `body`, then adopt
    /// whatever it drew. Every bake goes through here so the "flatten, draw,
    /// swap the image" plumbing lives in exactly one place.
    private func bake(into base: inout CGImage, _ body: (CGContext, Int, Int) -> Void) {
        let w = base.width
        let h = base.height
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        ctx.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))
        body(ctx, w, h)
        if let newImage = ctx.makeImage() {
            base = newImage
        }
    }

    /// Paste an already-rendered bitmap back onto the base image. `rect` uses
    /// annotation coordinates (top-left origin), hence the y-flip.
    /// `crisp` keeps the exact pixels — right for redactions like mosaic, where
    /// resampling would smear the block edges. Photographic content (magic
    /// erase) wants the smoothing instead, so it passes `false`.
    private func bake(snapshot: CGImage, in rect: CGRect, crisp: Bool, into base: inout CGImage) {
        bake(into: &base) { ctx, _, h in
            let r = rect.standardized
            let cgRect = CGRect(x: r.minX, y: CGFloat(h) - r.maxY, width: r.width, height: r.height)
            ctx.interpolationQuality = crisp ? .none : .high
            ctx.draw(snapshot, in: cgRect)
        }
    }

    /// Copy to clipboard. Priority: rubber-band selection → the selected
    /// shape's bounding region (framing with a drawing tool reads as a
    /// selection — e.g. a rectangle drawn with the 矩形 tool) → the whole
    /// composite. Returns a feedback message so it is always obvious what
    /// was copied.
    @discardableResult
    func copySelectionToClipboard() -> String? {
        guard let tab else { return nil }
        if selectionRect.width > 2, selectionRect.height > 2,
           let region = tab.renderRegion(selectionRect) {
            ClipboardService.writeImage(region)
            return "已复制选区 \(Int(region.width)) × \(Int(region.height)) 像素（⌘V 可粘贴为可拖动图层）"
        }
        if let ann = selectedAnnotation {
            // A floating pasted layer (e.g. a cut-moved selection) copies its
            // OWN pixels — excluding it would copy the white patch underneath.
            if case .pastedImage(_, let size, let image) = ann.kind {
                // 图层可能被拖过控制点改大小 —— 复制要拿"现在看到的那一块"。
                let out = Self.scaledImage(image, to: size) ?? image
                ClipboardService.writeImage(out)
                return "已复制选中图层 \(Int(size.width)) × \(Int(size.height)) 像素（⌘V 可粘贴）"
            }
            let box = ann.boundingBox.integral
            // Exclude the frame shape itself so its outline is not baked
            // into the copied pixels.
            if box.width >= 2, box.height >= 2, let region = tab.renderRegion(box, excluding: ann) {
                ClipboardService.writeImage(region)
                return "已复制选中图形所在区域 \(Int(region.width)) × \(Int(region.height)) 像素（⌘V 可粘贴）"
            }
        }
        if let full = tab.renderComposite() {
            ClipboardService.writeImage(full)
            return "已复制整张图片（框选局部区域后再 ⌘C 则只复制选区）"
        }
        return nil
    }

    /// 把图层位图缩放到当前显示尺寸（图层被拖控制点改过大小后，
    /// 复制 / 剪切要拿到"现在看到的那一块"，而不是原始像素）。
    static func scaledImage(_ image: CGImage, to size: CGSize) -> CGImage? {
        let w = max(1, Int(size.width.rounded()))
        let h = max(1, Int(size.height.rounded()))
        if abs(CGFloat(image.width) - CGFloat(w)) < 1, abs(CGFloat(image.height) - CGFloat(h)) < 1 {
            return image
        }
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// 剪切到剪贴板：复制之后把原位置清空。
    ///
    /// 三种作用对象各有各的"清空"语义：
    /// - 选区：框内像素刷白，完整落在框内的矢量标注一起带走（和拖动剪切一致）；
    /// - 浮动图层：删掉这个图层；
    /// - 选中形状：只删形状本身，不刷白（刷白会把底图内容也擦掉）。
    ///
    /// 清像素 / 删标注都会动文档，所以先压一次撤销快照；选区只是"框"，不进撤销栈。
    @discardableResult
    func cutSelectionToClipboard() -> String? {
        guard let tab else { return nil }

        if hasMarqueeSelection, selectionRect.width > 2, selectionRect.height > 2,
           let region = tab.renderRegion(selectionRect) {
            let rect = selectionRect.integral
            onWillMutate?()
            tab.annotations.removeAll { rect.contains($0.boundingBox) }
            if let filled = Self.bakedWhiteFill(in: rect, of: tab.baseImage) {
                tab.baseImage = filled
            }
            ClipboardService.writeImage(region)
            tab.markUnsaved()
            selectedAnnotation = nil
            clearSelection()
            onAnnotationsChanged?()
            needsDisplay = true
            return "已剪切选区 \(Int(region.width)) × \(Int(region.height)) 像素（原位置已清空，⌘V 粘贴成可拖动图层）"
        }

        if let ann = selectedAnnotation {
            if case .pastedImage(_, let size, let image) = ann.kind {
                onWillMutate?()
                ClipboardService.writeImage(Self.scaledImage(image, to: size) ?? image)
                tab.annotations.removeAll { $0.id == ann.id }
                selectedAnnotation = nil
                tab.markUnsaved()
                onAnnotationsChanged?()
                needsDisplay = true
                return "已剪切选中图层 \(Int(size.width)) × \(Int(size.height)) 像素（⌘V 可重新粘贴）"
            }
            let box = ann.boundingBox.integral
            if box.width >= 2, box.height >= 2, let region = tab.renderRegion(box, excluding: ann) {
                onWillMutate?()
                ClipboardService.writeImage(region)
                tab.annotations.removeAll { $0.id == ann.id }
                selectedAnnotation = nil
                tab.markUnsaved()
                onAnnotationsChanged?()
                needsDisplay = true
                return "已剪切选中图形所在区域 \(Int(region.width)) × \(Int(region.height)) 像素（图形已删除）"
            }
        }
        return nil
    }

    /// 粘贴落点（图像像素，**一定是整数**）。
    ///
    /// 有选区：从选区左上角错开 24px 放下（原地粘贴看起来像没反应）；
    /// 没选区：放在画面 1/4 处。两头都夹进画布。
    /// 对齐整数像素是硬要求 —— 带小数的落点会让整块图重新采样，
    /// 四周多出一圈更亮的细线、图里的字也会发虚（应用内复制粘贴时最明显）。
    static func pasteOrigin(selection: CGRect, imageSize: CGSize, canvasSize: CGSize) -> CGPoint {
        let maxX = max(0, canvasSize.width - imageSize.width)
        let maxY = max(0, canvasSize.height - imageSize.height)
        if selection.width > 2, selection.height > 2 {
            return CGPoint(x: min((selection.minX + 24).rounded(), maxX),
                           y: min((selection.minY + 24).rounded(), maxY))
        }
        return CGPoint(x: min((canvasSize.width / 4).rounded(), maxX),
                       y: min((canvasSize.height / 4).rounded(), maxY))
    }

    /// Paste the clipboard image as a floating, draggable layer. With an active
    /// selection the copy lands slightly offset from the selection (not exactly
    /// on top — pasting in place made it look like nothing happened); without a
    /// selection it lands near the image center. Returns a feedback message.
    @discardableResult
    func pasteFromClipboard() -> String? {
        guard let img = ClipboardService.readImage() else { return nil }
        return pasteImage(img)
    }

    /// 把一张现成的图贴成浮动图层（应用内 ⌘V / 外部剪贴板都走这里）。
    /// 落点一律对齐整数像素，尺寸就是位图尺寸 —— 1:1 贴图不做任何重采样。
    @discardableResult
    func pasteImage(_ img: CGImage) -> String? {
        guard let tab else { return nil }
        onWillMutate?()
        let imgSize = CGSize(width: img.width, height: img.height)
        let origin = Self.pasteOrigin(selection: selectionRect, imageSize: imgSize,
                                      canvasSize: tab.pixelSize)
        clearSelection()
        let ann = Annotation(
            kind: .pastedImage(origin: origin, size: imgSize, image: img),
            color: style.color,
            lineWidth: style.lineWidth
        )
        tab.annotations.append(ann)
        tab.markUnsaved()
        selectedAnnotation = ann
        onAnnotationsChanged?()
        needsDisplay = true
        // Pasted layer is what the user moves next.
        onRequestToolSwitch?(.select)
        return "已粘贴 \(Int(imgSize.width)) × \(Int(imgSize.height)) 像素（拖动放置，点击空白处固定）"
    }

    /// 改文字内容 / 字号 / 加粗 / 底色。**框的位置与宽度保持不变** ——
    /// 新文字在原来的宽度里重新自动换行；文字变高时框自己会长高。
    func updateText(annotation: Annotation, content: String, fontSize: CGFloat, bold: Bool, background: NSColor?) {
        guard case .text(let origin, let box, _, _, _, _) = annotation.kind else { return }
        onWillMutate?()
        annotation.kind = .text(origin: origin, size: box, content: Self.normalizedText(content),
                                fontSize: fontSize, bold: bold, backgroundColor: background)
        tab?.markUnsaved()
        onAnnotationsChanged?()
        needsDisplay = true
    }

    /// 输入框里的换行符统一成 `\n`（Windows 风格的 `\r\n` 会被当成两个换行）。
    private static func normalizedText(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// `color` 缺省时退回当前工具样式色；插入文字面板会显式传入自己的独立颜色。
    /// `background` 是文字底色，nil = 不铺底（「背景透明」）。
    /// 新文字的框按"不换行"的自然大小给（文字宽 + 白边），之后拖边中点收窄它就会自动换行。
    func insertText(origin: CGPoint, content: String, fontSize: CGFloat, bold: Bool, background: NSColor?, color: NSColor? = nil) {
        guard let tab else { return }
        let text = Self.normalizedText(content)
        guard !text.isEmpty else { return }
        onWillMutate?()
        let natural = AnnotationRenderer.measureText(content: text, fontSize: fontSize, bold: bold, maxWidth: nil)
        let pad = AnnotationRenderer.textPadding * 2
        // 框右端别伸出画面；伸不下了就在画面宽度内换行。
        let maxWidth = max(Annotation.textMinSize.width, tab.pixelSize.width - origin.x)
        let box = CGSize(
            width: min(max(Annotation.textMinSize.width, natural.width + pad), maxWidth),
            height: max(Annotation.textMinSize.height, natural.height + pad)
        )
        let ann = Annotation(
            kind: .text(origin: origin, size: box, content: text, fontSize: fontSize, bold: bold, backgroundColor: background),
            color: color ?? style.color,
            lineWidth: style.lineWidth
        )
        tab.annotations.append(ann)
        tab.markUnsaved()
        selectedAnnotation = ann
        onAnnotationsChanged?()
        needsDisplay = true
        // After insert, user moves the text block; double-click / text tool edits content.
        onRequestToolSwitch?(.select)
    }

    func updateSelectedStyle() {
        guard let ann = selectedAnnotation else { return }
        onWillMutate?()
        ann.color = style.color
        ann.lineWidth = style.lineWidth
        tab?.markUnsaved()
        onAnnotationsChanged?()
        needsDisplay = true
    }

    func applyCurrentStyleToSelected() {
        updateSelectedStyle()
    }

    private func pixelate(_ image: CGImage, cell: CGFloat) -> CGImage {
        let w = image.width
        let h = image.height
        let smallW = max(1, Int(CGFloat(w) / cell))
        let smallH = max(1, Int(CGFloat(h) / cell))

        // Downsample
        guard let ctxSmall = CGContext(
            data: nil, width: smallW, height: smallH, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        ctxSmall.interpolationQuality = .low
        ctxSmall.draw(image, in: CGRect(x: 0, y: 0, width: smallW, height: smallH))
        guard let small = ctxSmall.makeImage() else { return image }

        // Upsample nearest
        guard let ctxBig = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        ctxBig.interpolationQuality = .none
        ctxBig.draw(small, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctxBig.makeImage() ?? image
    }
}
