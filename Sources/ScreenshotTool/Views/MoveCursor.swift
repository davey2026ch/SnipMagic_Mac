import AppKit

/// 系统没有公开的"斜向缩放"和"四向移动"光标，这里按同样的风格自己画：
/// 黑色主体 + 白色描边，任何底色上都看得清；按 2 倍像素画，Retina 上不发虚。
enum CustomCursor {
    /// 四向移动十字（上下左右各一个箭头 + 中心小方点）。
    /// 选区内部、文本框内部、浮动图层内部共用这一个形状。
    static let move: NSCursor = make(axisLength: 10, rotationDegrees: 0, crossHeads: true, centerDot: true)
    /// 旧名字，保留给已有调用点。
    static let textMove = move
    /// "╲" 方向的双箭头（左上角 / 右下角控制点）。
    static let resizeTopLeftBottomRight: NSCursor = make(axisLength: 10, rotationDegrees: 45, crossHeads: false, centerDot: false)
    /// "╱" 方向的双箭头（右上角 / 左下角控制点）。
    static let resizeTopRightBottomLeft: NSCursor = make(axisLength: 10, rotationDegrees: -45, crossHeads: false, centerDot: false)

    private static let scale: CGFloat = 2
    private static let wing: CGFloat = 2.9
    private static let headLength: CGFloat = 4.4
    private static let shaftGap: CGFloat = 1.0
    private static let outline: CGFloat = 1.8

    /// 在"中心为原点、主轴竖直"的坐标系里画一支双箭头，再整体旋转。
    /// - Parameters:
    ///   - axisLength: 中心到箭头尖端的距离（点）。
    ///   - rotationDegrees: 逆时针旋转角度。
    ///   - crossHeads: 垂直方向也带一支（四向十字）。
    ///   - centerDot: 中心画一个小方点。
    private static func make(axisLength: CGFloat, rotationDegrees: CGFloat, crossHeads: Bool, centerDot: Bool) -> NSCursor {
        let reach = axisLength + outline + 1
        let radians = abs(rotationDegrees) * .pi / 180
        // 旋转后占的最大半径：四向十字就是 reach；单支箭头取主轴在横 / 竖上的投影的较大者。
        let halfExtent = crossHeads ? reach : reach * max(cos(radians), sin(radians))
        let side = ceil(halfExtent * 2)
        let pixels = Int(side * scale)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let graphics = NSGraphicsContext(bitmapImageRep: rep) else {
            return crossHeads ? .openHand : .arrow
        }
        rep.size = NSSize(width: side, height: side)

        // 箭头（三角形）
        let heads = NSBezierPath()
        appendHead(to: heads, tip: NSPoint(x: 0, y: axisLength))
        appendHead(to: heads, tip: NSPoint(x: 0, y: -axisLength))
        if crossHeads {
            appendHead(to: heads, tip: NSPoint(x: axisLength, y: 0), horizontal: true)
            appendHead(to: heads, tip: NSPoint(x: -axisLength, y: 0), horizontal: true)
        }

        // 骨架（不穿过箭头）
        let shaft = NSBezierPath()
        let shaftEnd = axisLength - headLength - shaftGap
        shaft.move(to: NSPoint(x: 0, y: -shaftEnd))
        shaft.line(to: NSPoint(x: 0, y: shaftEnd))
        if crossHeads {
            shaft.move(to: NSPoint(x: -shaftEnd, y: 0))
            shaft.line(to: NSPoint(x: shaftEnd, y: 0))
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        let cg = graphics.cgContext
        cg.scaleBy(x: scale, y: scale)
        cg.translateBy(x: side / 2, y: side / 2)
        if rotationDegrees != 0 {
            cg.rotate(by: rotationDegrees * .pi / 180)
        }
        cg.setLineCap(.round)
        cg.setLineJoin(.round)

        // 先用白色铺一圈粗边，黑色主体才在任何底色上都看得清。
        cg.setStrokeColor(NSColor.white.cgColor)
        cg.setLineWidth(1.3 + outline * 2)
        cg.addPath(shaft.cgPath)
        cg.strokePath()
        NSColor.white.setFill()
        heads.lineWidth = outline * 2
        NSColor.white.setStroke()
        heads.fill()
        heads.stroke()

        cg.setStrokeColor(NSColor.black.cgColor)
        cg.setLineWidth(1.3)
        cg.addPath(shaft.cgPath)
        cg.strokePath()
        heads.lineWidth = 1.1
        NSColor.black.setStroke()
        NSColor.black.setFill()
        heads.fill()
        heads.stroke()

        if centerDot {
            // 中心一个白色小方点（和系统"移动"类光标的习惯一致）
            let dot: CGFloat = 2.0
            NSColor.white.setFill()
            NSBezierPath(rect: NSRect(x: -dot / 2, y: -dot / 2, width: dot, height: dot)).fill()
        }

        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: NSSize(width: side, height: side))
        image.addRepresentation(rep)
        return NSCursor(image: image, hotSpot: NSPoint(x: side / 2, y: side / 2))
    }

    /// 以 `tip` 为尖端、朝中心收拢的三角形（主轴竖直；`horizontal` 时主轴横过来）。
    private static func appendHead(to path: NSBezierPath, tip: NSPoint, horizontal: Bool = false) {
        if horizontal {
            let inward: CGFloat = tip.x > 0 ? -headLength : headLength
            path.move(to: tip)
            path.line(to: NSPoint(x: tip.x + inward, y: tip.y - wing))
            path.line(to: NSPoint(x: tip.x + inward, y: tip.y + wing))
        } else {
            let inward: CGFloat = tip.y > 0 ? -headLength : headLength
            path.move(to: tip)
            path.line(to: NSPoint(x: tip.x - wing, y: tip.y + inward))
            path.line(to: NSPoint(x: tip.x + wing, y: tip.y + inward))
        }
        path.close()
    }
}
