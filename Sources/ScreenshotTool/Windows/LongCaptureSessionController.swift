import AppKit
import ScreenCaptureKit

protocol LongCaptureSessionDelegate: AnyObject {
    func longCaptureSession(_ session: LongCaptureSessionController, didFinish image: CGImage)
    func longCaptureSessionDidCancel(_ session: LongCaptureSessionController)
}

/// Owns the main-thread UI and the lifetime of a single region stream.
final class LongCaptureSessionController {
    private let screen: NSScreen
    private let region: CGRect          // global (bottom-left origin) coords
    private weak var delegate: LongCaptureSessionDelegate?

    private var borderWindow: NSWindow?
    private var controlPanel: ControlPanel?
    private var previewPanel: NSPanel?
    private var previewImageView: NSImageView?

    private var state: SessionState = .idle
    private var activityToken: NSObjectProtocol?
    private struct Capture {
        let stream: SCStream
        let output: LongCaptureOutput
        let filter: SCContentFilter
        let configuration: SCStreamConfiguration
    }
    private var capture: Capture?
    private var streamInterrupted = false

    private enum SessionState {
        case idle, running, finishing, done
    }

    // MARK: - UI references (built in start())

    private var statusLabel: NSTextField!
    private var hintLabel: NSTextField!
    private var warningLabel: NSTextField!

    init(screen: NSScreen, region: CGRect) {
        self.screen = screen
        self.region = region
    }

    deinit {
        activityToken.map { ProcessInfo.processInfo.endActivity($0) }
    }

    // MARK: - Lifecycle

    func start(delegate: LongCaptureSessionDelegate, initial: CGImage) {
        self.delegate = delegate
        guard state == .idle else { return }
        state = .running

        // Prevent App Nap while the user scrolls inside another app.
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "长截图拼接进行中"
        )

        buildBorderWindow()
        buildControlPanel()
        buildPreviewPanel()

        let output = LongCaptureOutput(initial: initial, wantsPreview: previewImageView != nil,
                                       onProgress: { [weak self] in self?.apply($0) },
                                       onStop: { [weak self] in self?.streamStopped() })
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(
            x: region.minX - screen.frame.minX, y: screen.frame.maxY - region.maxY,
            width: region.width, height: region.height
        )
        config.width = initial.width
        config.height = initial.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 5
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.colorSpaceName = CGColorSpace.sRGB
        config.captureResolution = .best
        let windows = ownWindowNumbers()
        Task { @MainActor [self] in
            do {
                let filter = try await ScreenCaptureService.shared.contentFilter(
                    screen: screen, excludingWindowNumbers: windows)
                guard state != .done else { return }
                let stream = SCStream(filter: filter, configuration: config, delegate: output)
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
                try await stream.startCapture()
                guard state != .done else {
                    try? await stream.stopCapture()
                    return
                }
                capture = Capture(stream: stream, output: output, filter: filter, configuration: config)
                // The user can press Done while ScreenCaptureKit is starting.
                if state == .finishing { stopAndDrain() }
            } catch {
                guard state != .done else { return }
                if state == .finishing {
                    output.finish(finalSample: nil) { [weak self] in self?.complete($0) }
                } else {
                    cancel()
                    let alert = NSAlert(error: error)
                    alert.runModal()
                }
            }
        }
    }

    private func teardown() {
        capture = nil
        borderWindow?.orderOut(nil)
        borderWindow = nil
        controlPanel?.orderOut(nil)
        controlPanel = nil
        previewPanel?.orderOut(nil)
        previewPanel = nil
        activityToken.map { ProcessInfo.processInfo.endActivity($0) }
        activityToken = nil
    }

    @objc func cancel() {
        guard state == .running || state == .finishing else { return }
        let needsStop = state == .running
        state = .done
        if needsStop, let capture {
            Task { try? await capture.stream.stopCapture() }
        }
        teardown()
        delegate?.longCaptureSessionDidCancel(self)
    }

    @objc func finish() {
        guard state == .running else { return }
        state = .finishing
        statusLabel?.stringValue = "正在生成长截图…"
        stopAndDrain()
    }

    // A system-initiated stop must not trigger another screen capture.
    private func streamStopped() {
        guard state == .running else { return }
        streamInterrupted = true
        finish()
    }

    private func stopAndDrain() {
        guard let capture else { return }
        if streamInterrupted {
            capture.output.finish(finalSample: nil) { [weak self] in self?.complete($0) }
            return
        }
        Task { @MainActor [self] in
            try? await capture.stream.stopCapture()
            guard state == .finishing else { return }
            // One last region sample covers scrolling just before Done, even
            // when the stream has not delivered its next frame yet.
            let final = try? await SCScreenshotManager.captureSampleBuffer(
                contentFilter: capture.filter, configuration: capture.configuration)
            capture.output.finish(finalSample: final?.imageBuffer) { [weak self] in
                self?.complete($0)
            }
        }
    }

    private func complete(_ image: CGImage?) {
        guard state == .finishing else { return }
        state = .done
        teardown()
        if let image {
            delegate?.longCaptureSession(self, didFinish: image)
        } else {
            delegate?.longCaptureSessionDidCancel(self)
        }
    }

    private func ownWindowNumbers() -> [Int] {
        var numbers: [Int] = []
        if let n = borderWindow?.windowNumber { numbers.append(n) }
        if let n = controlPanel?.windowNumber { numbers.append(n) }
        if let n = previewPanel?.windowNumber { numbers.append(n) }
        return numbers
    }

    private func apply(_ progress: LongCaptureOutput.Progress) {
        guard state == .running else { return }
        statusLabel.stringValue = "已拼接 \(Self.fmt(progress.rows)) px"
        if progress.gaps > 0 {
            warningLabel.stringValue = "⚠️ \(progress.gaps) 处可能缺失（滚动过快）"
            warningLabel.isHidden = false
        }
        if let preview = progress.preview {
            previewImageView?.image = NSImage(cgImage: preview,
                size: NSSize(width: preview.width, height: preview.height))
        }
        if progress.capped { finish() }
    }

    private static func fmt(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    // MARK: - UI construction

    private func buildBorderWindow() {
        let border: CGFloat = 2
        let frame = region.insetBy(dx: -border, dy: -border)
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        window.level = .floating
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false

        let view = BorderView(frame: NSRect(origin: .zero, size: frame.size))
        view.borderColor = Theme.accent
        view.borderWidth = border
        window.contentView = view
        window.orderFrontRegardless()
        borderWindow = window
    }

    private func buildControlPanel() {
        let panel = ControlPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.onEscape = { [weak self] in self?.cancel() }
        panel.onEnter = { [weak self] in self?.finish() }

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 64))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 0.92).cgColor
        container.layer?.cornerRadius = 10

        let doneBtn = Self.makePanelButton(title: "✓ 完成", bg: Theme.accent, fg: .white)
        doneBtn.action = #selector(finish)
        doneBtn.target = self
        let cancelBtn = Self.makePanelButton(title: "✕ 取消", bg: NSColor(calibratedWhite: 0.28, alpha: 1), fg: .white)
        cancelBtn.action = #selector(cancel)
        cancelBtn.target = self

        statusLabel = NSTextField(labelWithString: "已拼接 0 px")
        statusLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        statusLabel.textColor = .white

        hintLabel = NSTextField(labelWithString: "在目标窗口中滚动，自动拼接")
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = NSColor(calibratedWhite: 0.72, alpha: 1)

        warningLabel = NSTextField(labelWithString: "")
        warningLabel.font = .systemFont(ofSize: 11, weight: .medium)
        warningLabel.textColor = NSColor.systemOrange
        warningLabel.isHidden = true

        let textStack = NSStackView(views: [statusLabel, hintLabel, warningLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2

        let stack = NSStackView(views: [doneBtn, cancelBtn, textStack])
        stack.orientation = .horizontal
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])

        panel.contentView = container

        // Place below the region (above if it would fall off-screen).
        let vf = screen.visibleFrame
        var origin = NSPoint(
            x: region.midX - panel.frame.width / 2,
            y: region.minY - panel.frame.height - 12
        )
        if origin.y < vf.minY {
            origin.y = region.maxY + 12
        }
        if origin.y + panel.frame.height > vf.maxY {
            origin.y = vf.minY + 8
        }
        origin.x = min(max(origin.x, vf.minX + 8), vf.maxX - panel.frame.width - 8)
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
        controlPanel = panel
    }

    private func buildPreviewPanel() {
        let vf = screen.visibleFrame
        let width: CGFloat = 200
        let height = min(max(region.height, 200), 520)

        var origin: NSPoint?
        if region.maxX + 14 + width <= vf.maxX {
            origin = NSPoint(x: region.maxX + 14, y: region.midY - height / 2)
        } else if region.minX - 14 - width >= vf.minX {
            origin = NSPoint(x: region.minX - 14 - width, y: region.midY - height / 2)
        }
        guard var o = origin else { return }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false

        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.white.cgColor
        container.layer?.cornerRadius = 8
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = 1
        container.layer?.borderColor = NSColor(calibratedWhite: 0.8, alpha: 1).cgColor

        let caption = NSTextField(labelWithString: "拼接预览")
        caption.font = .systemFont(ofSize: 10, weight: .medium)
        caption.textColor = .white
        caption.alignment = .center
        caption.wantsLayer = true
        caption.layer?.backgroundColor = NSColor(calibratedWhite: 0, alpha: 0.55).cgColor
        caption.layer?.cornerRadius = 4

        let imageView = NSImageView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        imageView.imageScaling = .scaleProportionallyDown
        imageView.autoresizingMask = [.width, .height]
        container.addSubview(imageView)

        caption.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(caption)
        NSLayoutConstraint.activate([
            caption.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            caption.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6)
        ])

        panel.contentView = container
        o.y = min(max(o.y, vf.minY + 8), vf.maxY - height - 8)
        panel.setFrameOrigin(o)
        panel.orderFrontRegardless()
        previewPanel = panel
        previewImageView = imageView
    }

    private static func makePanelButton(title: String, bg: NSColor, fg: NSColor) -> NSButton {
        let b = NSButton(title: title, target: nil, action: nil)
        b.isBordered = false
        b.wantsLayer = true
        b.layer?.backgroundColor = bg.cgColor
        b.layer?.cornerRadius = 6
        b.font = .systemFont(ofSize: 13, weight: .semibold)
        b.contentTintColor = fg
        // Bordered buttons ignore textColor; use attributed title for FG color.
        b.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: fg
        ])
        b.widthAnchor.constraint(equalToConstant: 72).isActive = true
        b.heightAnchor.constraint(equalToConstant: 28).isActive = true
        return b
    }
}

// MARK: - Helper views

final class BorderView: NSView {
    var borderColor: NSColor = .systemBlue
    var borderWidth: CGFloat = 2

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect: bounds.insetBy(dx: borderWidth / 2, dy: borderWidth / 2))
        path.lineWidth = borderWidth
        borderColor.setStroke()
        path.stroke()
    }
}

/// Floating, non-activating panel: Esc cancels, Return finishes (when key).
final class ControlPanel: NSPanel {
    var onEscape: (() -> Void)?
    var onEnter: (() -> Void)?

    override var canBecomeKey: Bool { true }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: // Esc
            onEscape?()
        case 36: // Return
            onEnter?()
        default:
            super.keyDown(with: event)
        }
    }
}
