import CoreMedia
import ScreenCaptureKit

/// ScreenCaptureKit delivers directly to one serial worker. The stream's bounded
/// surface pool provides backpressure, without a second queue of full-size images.
/// All mutable stitching state (including the final snapshot) lives on this queue.
final class LongCaptureOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Progress {
        let rows: Int
        let gaps: Int
        let capped: Bool
        let preview: CGImage?
    }

    let queue = DispatchQueue(label: "com.mimo.snipmagic.longcapture", qos: .userInitiated)
    private let builder: LongScreenshotBuilder
    private let height: Int
    private let wantsPreview: Bool
    private let onProgress: (Progress) -> Void
    private let onStop: () -> Void
    private var progressScheduled = false
    private var lastTime = -Double.infinity
    private var closed = false

    init(initial: CGImage, wantsPreview: Bool, onProgress: @escaping (Progress) -> Void,
         onStop: @escaping () -> Void) {
        builder = LongScreenshotBuilder(width: initial.width)
        height = initial.height
        self.wantsPreview = wantsPreview
        self.onProgress = onProgress
        self.onStop = onStop
        super.init()
        // Use the exact selection shown to the user, even if they start
        // scrolling before the first stream callback arrives.
        queue.async {
            if let pixels = PixelBuffer(image: initial) { self.process(pixels) }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.onStop() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let sample = sampleBuffer.imageBuffer else { return }
        receive(sample, at: sampleBuffer.presentationTimeStamp.seconds)
    }

    func receive(_ sample: CVPixelBuffer, at time: Double) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !closed, !builder.capped, time.isFinite, time > lastTime else { return }
        lastTime = time
        consume(sample)
    }

    private func consume(_ sample: CVPixelBuffer) {
        if let pixels = PixelBuffer(sample: sample, width: builder.width, height: height) {
            process(pixels)
        }
    }

    private func process(_ pixels: PixelBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        let event = builder.process(frame: FrameData(buffer: pixels), at: now)
        switch event {
        case .noChange, .skipped, .scrolledUp: return
        case .started, .capped:
            publishProgress()
        case .appended, .gap:
            // Coalesce UI work, including the last update when scrolling stops.
            guard !progressScheduled else { return }
            progressScheduled = true
            queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                guard let self, !self.closed, !self.builder.capped else { return }
                self.progressScheduled = false
                self.publishProgress()
            }
        }
    }

    private func publishProgress() {
        let preview = wantsPreview ? builder.makePreviewImage(maxPixelWidth: 360) : nil
        let progress = Progress(rows: builder.canvasRows, gaps: builder.gapCount,
                                capped: builder.capped, preview: preview)
        DispatchQueue.main.async { self.onProgress(progress) }
    }

    /// Enqueued after stopCapture. Earlier callbacks must drain before the final
    /// sample, and late callbacks must never mutate the returned image's storage.
    func finish(finalSample: CVPixelBuffer?, completion: @escaping (CGImage?) -> Void) {
        queue.async {
            guard !self.closed else { return }
            self.closed = true
            if !self.builder.capped, let finalSample { self.consume(finalSample) }
            let image = self.builder.finish()
            DispatchQueue.main.async { completion(image) }
        }
    }
}
