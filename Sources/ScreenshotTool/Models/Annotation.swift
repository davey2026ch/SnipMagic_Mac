import AppKit

enum ToolKind: String, CaseIterable {
    case select
    /// 擦除刷：在画布上刷出「要抹掉的区域」，供「魔法消除」使用。
    /// 它不产生标注，只是给云端擦除画选区（比矩形框自由）。
    case eraseBrush
    case view
    case text
    case arrow
    case line
    case pen
    case rect
    case roundedRect
    case ellipse
    case solidRect
    case solidRoundedRect
    case solidEllipse
    case number

    var displayName: String {
        switch self {
        case .select: return "框选"
        case .eraseBrush: return "擦除刷（刷出要抹掉的区域）"
        case .view: return "查看"
        case .text: return "文本"
        case .arrow: return "箭头"
        case .line: return "直线"
        case .pen: return "画笔"
        case .rect: return "矩形"
        case .roundedRect: return "圆角矩形"
        case .ellipse: return "椭圆"
        case .solidRect: return "实心矩形"
        case .solidRoundedRect: return "实心圆角"
        case .solidEllipse: return "实心椭圆"
        case .number: return "序号"
        }
    }

    /// 侧栏的悬浮提示。除了名字，还要说清"点一下之后会发生什么" ——
    /// 「画一笔就自动退出」和「双击锁定后连续画」这两条规则光看图标猜不出来。
    var tooltip: String {
        switch self {
        case .select:
            return "框选：拖出一个框；拖 8 个控制点精确改大小；框内拖动=剪切移动，⌥拖动=复制移动，⌘C/⌘X 复制剪切选区"
        case .view:
            return "查看：只滚动、缩放；进入时把浮动图层与标注「定版」烙进画面（⌘Z 可退回）"
        case .eraseBrush:
            return "擦除刷（刷出要抹掉的区域）"
        case .text:
            return "文本：单击放置文本框，输入完成后自动回到「框选」"
        case .number:
            return "序号：单击盖一个编号，自动回到「框选」（选中本工具时可改编号值）"
        default:
            return "\(displayName)：单击后画一笔，自动回到「框选」；双击本按钮可锁定，锁定后连续画"
        }
    }

    /// 一次性工具：在画布上落一个东西之后就"用完即走"，自动退回「框选」。
    /// 持久模式（框选 / 查看 / 擦除刷）不在此列 —— 它们本身就是"一直待着"的工具。
    var isOneShot: Bool {
        switch self {
        case .select, .view, .eraseBrush: return false
        default: return true
        }
    }

    /// 支持锁定的工具：双击锁定后可以连着画好几个（类似 Office 里锁定的格式刷），
    /// 不必每画一笔就回头点一次按钮。文本 / 序号 / 擦除刷不在此列。
    var supportsLock: Bool {
        switch self {
        case .arrow, .line, .pen, .rect, .roundedRect, .ellipse,
             .solidRect, .solidRoundedRect, .solidEllipse:
            return true
        default:
            return false
        }
    }

    var systemImage: String {
        switch self {
        case .select: return "square.dashed"
        case .eraseBrush: return "paintbrush.pointed"
        case .view: return "eye"
        case .text: return "textformat.alt"
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .pen: return "scribble.variable"
        case .rect: return "rectangle"
        case .roundedRect: return "app.dashed"
        case .ellipse: return "oval"
        case .solidRect: return "rectangle.fill"
        case .solidRoundedRect: return "app.fill"
        case .solidEllipse: return "oval.fill"
        case .number: return "1.circle.fill"
        }
    }

    /// Ultra-short label used when SF Symbol is unavailable.
    var shortLabel: String {
        switch self {
        case .select: return "选"
        case .eraseBrush: return "刷"
        case .view: return "看"
        case .text: return "T"
        case .arrow: return "↗"
        case .line: return "／"
        case .pen: return "笔"
        case .rect: return "□"
        case .roundedRect: return "▢"
        case .ellipse: return "○"
        case .solidRect: return "■"
        case .solidRoundedRect: return "▣"
        case .solidEllipse: return "●"
        case .number: return "①"
        }
    }
}

enum AnnotationKind {
    case arrow(start: CGPoint, end: CGPoint)
    case line(start: CGPoint, end: CGPoint)
    case pen(points: [CGPoint])
    case rect(rect: CGRect, rounded: Bool)
    case ellipse(rect: CGRect)
    case solidRect(rect: CGRect, rounded: Bool)
    case solidEllipse(rect: CGRect)
    /// 文本框。`size` 是用户可拖的框（图像像素）：
    /// - `size.width` = 换行宽度，文字排到这个宽度就自动折行；
    /// - `size.height` = 框高，文字从框顶往下排；文字比框高时框自动长到文字那么高。
    case text(origin: CGPoint, size: CGSize, content: String, fontSize: CGFloat, bold: Bool, backgroundColor: NSColor?)
    case number(center: CGPoint, value: Int)
    case mosaic(rect: CGRect, cellSize: CGFloat, snapshot: CGImage)
    case pastedImage(origin: CGPoint, size: CGSize, image: CGImage)
}

final class Annotation {
    let id: UUID
    var kind: AnnotationKind
    var color: NSColor
    var lineWidth: CGFloat

    init(kind: AnnotationKind, color: NSColor, lineWidth: CGFloat) {
        self.id = UUID()
        self.kind = kind
        self.color = color
        self.lineWidth = lineWidth
    }

    var boundingBox: CGRect {
        switch kind {
        case .arrow(let s, let e), .line(let s, let e):
            return CGRect(x: min(s.x, e.x), y: min(s.y, e.y),
                          width: abs(e.x - s.x), height: abs(e.y - s.y))
            .insetBy(dx: -lineWidth, dy: -lineWidth)
        case .pen(let points):
            guard let first = points.first else { return .zero }
            var box = CGRect(origin: first, size: .zero)
            for p in points.dropFirst() {
                box = box.union(CGRect(origin: p, size: .zero))
            }
            return box.insetBy(dx: -lineWidth * 2, dy: -lineWidth * 2)
        case .rect(let r, _), .ellipse(let r), .solidRect(let r, _), .solidEllipse(let r), .mosaic(let r, _, _):
            return r.standardized.insetBy(dx: -lineWidth, dy: -lineWidth)
        case .text:
            return textFrame
        case .number(let center, _):
            let r: CGFloat = 22
            return CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        case .pastedImage(let origin, let size, _):
            return CGRect(origin: origin, size: size)
        }
    }

    /// 文本标注真正占住的框：宽 = 框宽，高 = max(框高, 文字排完的高度)。
    /// 文字变多 / 变大后比框还高时，框跟着长高，保证字不会被框"截掉"。
    var textFrame: CGRect {
        guard case .text(let origin, let box, let content, let fontSize, let bold, _) = kind else {
            return boundingBox
        }
        let width = max(Self.textMinSize.width, box.width)
        let text = AnnotationRenderer.measureText(
            content: content, fontSize: fontSize, bold: bold,
            maxWidth: width - AnnotationRenderer.textPadding * 2
        )
        let height = max(box.height, text.height + AnnotationRenderer.textPadding * 2)
        return CGRect(origin: origin, size: CGSize(width: width, height: height))
    }

    /// 文本框的最小尺寸（再小就放不下一个字、也捏不住控制点）。
    static let textMinSize = CGSize(width: 20, height: 20)

    func contains(_ point: CGPoint) -> Bool {
        switch kind {
        case .arrow(let s, let e), .line(let s, let e):
            return distanceToSegment(point, s, e) <= max(lineWidth + 6, 10)
        case .pen(let points):
            guard points.count > 1 else { return false }
            for i in 0..<(points.count - 1) {
                if distanceToSegment(point, points[i], points[i + 1]) <= max(lineWidth + 6, 10) {
                    return true
                }
            }
            return false
        case .text, .number, .pastedImage:
            return boundingBox.insetBy(dx: -4, dy: -4).contains(point)
        default:
            return boundingBox.contains(point)
        }
    }

    func copyAnnotation() -> Annotation {
        let copy = Annotation(kind: kind, color: color, lineWidth: lineWidth)
        return copy
    }
}

private func distanceToSegment(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
    let abx = b.x - a.x
    let aby = b.y - a.y
    let apx = p.x - a.x
    let apy = p.y - a.y
    let ab2 = abx * abx + aby * aby
    if ab2 < 0.0001 { return hypot(apx, apy) }
    var t = (apx * abx + apy * aby) / ab2
    t = max(0, min(1, t))
    let cx = a.x + abx * t
    let cy = a.y + aby * t
    return hypot(p.x - cx, p.y - cy)
}

struct EditorStyle {
    var color: NSColor = .systemRed
    var lineWidth: CGFloat = 4
    var mosaicCell: CGFloat = 10
    var numberValue: Int = 1
    var tool: ToolKind = .select
}

/// 一笔刷子涂抹：图像坐标的点串 + 落笔时使用的半径。
///
/// 它不产生标注，只是「魔法消除」要抹掉的区域，所以既不进 `annotations`，
/// 也没法跟着标注一起被画出来 —— 但它**必须进撤销快照**，否则刷错了退不回去。
struct EraseStroke {
    var points: [CGPoint]
    var radius: CGFloat
}

enum SelectionHandle: CaseIterable {
    case topLeft, top, topRight
    case left, right
    case bottomLeft, bottom, bottomRight
    case start, end
    case body
}

/// 选区和浮动图层拖控制点的纯几何规则（不碰 AppKit 事件，方便离屏验证）。
///
/// - 只动被拖的那条边 / 那个角，对边（角）原地不动；
/// - 拖过对边就停在 `minSize`，**不翻成负宽高** —— 负尺寸的 `CGRect`
///   在绘制、裁剪、`contains` 里的行为都不直观，用户也很难预期。
enum BoxResize {
    static func resized(_ start: CGRect, handle: SelectionHandle, pointer: CGPoint,
                        minSize: CGSize) -> CGRect {
        let r = start.standardized
        var minX = r.minX, minY = r.minY, maxX = r.maxX, maxY = r.maxY
        let minW = max(1, minSize.width)
        let minH = max(1, minSize.height)
        switch handle {
        case .topLeft:
            minX = min(pointer.x, maxX - minW)
            minY = min(pointer.y, maxY - minH)
        case .top:
            minY = min(pointer.y, maxY - minH)
        case .topRight:
            maxX = max(pointer.x, minX + minW)
            minY = min(pointer.y, maxY - minH)
        case .left:
            minX = min(pointer.x, maxX - minW)
        case .right:
            maxX = max(pointer.x, minX + minW)
        case .bottomLeft:
            minX = min(pointer.x, maxX - minW)
            maxY = max(pointer.y, minY + minH)
        case .bottom:
            maxY = max(pointer.y, minY + minH)
        case .bottomRight:
            maxX = max(pointer.x, minX + minW)
            maxY = max(pointer.y, minY + minH)
        default:
            break
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

/// 文本框拖控制点的纯几何规则（不碰 AppKit 事件，方便离屏验证）。
///
/// - 四个**直角**：整体等比缩放 —— 框跟着鼠标角走，字号按同一个比例变大变小；
/// - 四条边**中点**：只改宽或只改高 —— 改宽度后文字在新的宽度里重新自动换行。
enum TextBoxResize {
    static let minFontSize: CGFloat = 8
    static let maxFontSize: CGFloat = 200

    /// 拖直角：`opposite` 是不动的那个角，`pointer` 是当前鼠标位置。
    /// 返回新框与新字号；对角线被拖反了（鼠标越过对角）按绝对值算，不会出负宽高。
    static func scaleCorner(startBox: CGRect, startFontSize: CGFloat,
                            opposite: CGPoint, pointer: CGPoint) -> (box: CGRect, fontSize: CGFloat) {
        let startDiag = max(hypot(startBox.width, startBox.height), 1)
        let dragged = hypot(pointer.x - opposite.x, pointer.y - opposite.y)
        var factor = dragged / startDiag
        // 字号有上下限 → 反推缩放比例的上下限，框和字永远一起停住。
        let minFactor = max(minFontSize / max(startFontSize, 1), Annotation.textMinSize.width / max(startBox.width, 1))
        let maxFactor = maxFontSize / max(startFontSize, 1)
        factor = min(maxFactor, max(minFactor, factor))
        let size = CGSize(width: startBox.width * factor, height: startBox.height * factor)
        let origin = CGPoint(
            x: opposite.x + (startBox.minX - opposite.x) * factor,
            y: opposite.y + (startBox.minY - opposite.y) * factor
        )
        return (CGRect(origin: origin, size: size), startFontSize * factor)
    }

    /// 拖边中点：只动一条边，对面的边不动。
    static func resizeEdge(startBox: CGRect, handle: SelectionHandle, pointer: CGPoint) -> CGRect {
        let minSize = Annotation.textMinSize
        var r = startBox
        switch handle {
        case .left:
            r.origin.x = min(startBox.maxX - minSize.width, pointer.x)
            r.size.width = startBox.maxX - r.minX
        case .right:
            r.size.width = max(minSize.width, pointer.x - startBox.minX)
        case .top:
            r.origin.y = min(startBox.maxY - minSize.height, pointer.y)
            r.size.height = startBox.maxY - r.minY
        case .bottom:
            r.size.height = max(minSize.height, pointer.y - startBox.minY)
        default:
            break
        }
        return r
    }
}
