#if os(iOS)
import AVFoundation
import LazySendScan
import os

private let feedLog = Logger(subsystem: "LazySend", category: "ScanFrameFeed")

/// The camera's live frames for the page outline: each BGRA frame of the video output is made small here and goes to the Rust
/// scanner (searched by the corner model and followed by the tracker) from a queue of its own, so a model run never holds up the
/// frames behind it. Frames that come sooner than the tracker wants one after the last searched are passed over before any work,
/// and so are frames that come while one is still being worked on. The model sees the frame turned upright and the outline comes
/// back in the frame as the sensor gives it, since it is drawn there.
final class ScanFrameFeed: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let work = DispatchQueue(label: "LazySend.scan.track", qos: .userInitiated)
    private let live: LiveScannerProtocol
    private var deliver: (@Sendable (LiveQuadUpdate) -> Void)?
    private var working = false
    /// Counts starts and stops, so a frame that was queued before a stop is not handed over after it.
    private var generation = 0
    /// A phone held upright shows the back camera's frames turned a quarter clockwise.
    private var turn = 90

    init(live: LiveScannerProtocol) {
        self.live = live
    }

    func start(_ deliver: @escaping @Sendable (LiveQuadUpdate) -> Void) {
        lock.lock()
        self.deliver = deliver
        generation += 1
        lock.unlock()
    }

    func stop() {
        lock.lock()
        deliver = nil
        generation += 1
        lock.unlock()
    }

    /// The preview's turn (clockwise degrees, a multiple of 90) that shows the sensor's frames upright.
    func setUprightTurn(_ angle: CGFloat) {
        let quarters = Int((Double(angle) / 90).rounded())
        lock.lock()
        turn = ((quarters % 4 + 4) % 4) * 90
        lock.unlock()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let seconds = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        guard seconds.isFinite, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ms = seconds * 1000
        lock.lock()
        let wanted = deliver != nil && !working
        let upright = turn
        let started = generation
        lock.unlock()
        let warm = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.fair.rawValue
        guard wanted, (try? live.due(timestampMs: ms, warm: warm)) == true, let frame = ScanFrameFeed.small(pixels) else { return }
        lock.lock()
        working = true
        lock.unlock()
        work.async {
            let update: LiveUpdate?
            do {
                update = try self.live.processBgra(frame: frame.bytes, width: frame.width, height: frame.height,
                                                   rowStride: frame.rowStride, rotationDegrees: Int32(upright), timestampMs: ms)
            } catch {
                feedLog.error("A frame was not read: \(String(describing: error), privacy: .public)")
                update = nil
            }
            self.lock.lock()
            let current = self.generation == started ? self.deliver : nil
            self.working = false
            self.lock.unlock()
            if let update { current?(update.quadUpdate) }
        }
    }

    struct Frame {
        let bytes: Data
        let width: UInt32
        let height: UInt32
        let rowStride: UInt32
    }

    /// The long side the tracker looks at, as in the scanner's `ANALYSIS_LONG_SIDE`.
    static let analysisLongSide = 480

    /// The frame made small enough for the tracker before it crosses into the Rust core, which would otherwise copy the whole
    /// frame several times (12 MP is 48 MB); nil when it is not a BGRA frame. The camera's buffer is not kept.
    static func small(_ pixelBuffer: CVPixelBuffer) -> Frame? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        return small(bgra: UnsafeRawPointer(base), width: CVPixelBufferGetWidth(pixelBuffer),
                     height: CVPixelBufferGetHeight(pixelBuffer), bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer))
    }

    /// A BGRA frame (rows `bytesPerRow` bytes apart, which may be more than a row needs) split into blocks of `step` x `step` pixels,
    /// `step` the smallest whole number that brings the long side to at most `maxLongSide`; each block gives one pixel, the mean of
    /// four of its pixels (at a quarter and three quarters of the block each way, rounded), exactly as the scanner's own downscaling
    /// does (`frame::downscaled` in lazy-scan), so the work is bounded by the small frame's size, not the camera's. The sharpness
    /// and brightness gates and the model were tuned on this result. Nil when the sizes do not add up.
    static func small(bgra: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int, maxLongSide: Int = analysisLongSide) -> Frame? {
        guard width > 0, height > 0, maxLongSide > 0, bytesPerRow >= width * 4 else { return nil }
        let step = max((max(width, height) + maxLongSide - 1) / maxLongSide, 1)
        let outWidth = max(width / step, 1)
        let outHeight = max(height / step, 1)
        let near = step / 4
        let far = 3 * step / 4
        let source = base(bgra)
        var bytes = Data(count: outWidth * outHeight * 4)
        bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let out = raw.bindMemory(to: UInt8.self)
            for oy in 0..<outHeight {
                let y0 = min(oy * step + near, height - 1) * bytesPerRow
                let y1 = min(oy * step + far, height - 1) * bytesPerRow
                for ox in 0..<outWidth {
                    let x0 = min(ox * step + near, width - 1) * 4
                    let x1 = min(ox * step + far, width - 1) * 4
                    let o = (oy * outWidth + ox) * 4
                    for channel in 0..<3 {
                        let sum = Int(source[y0 + x0 + channel]) + Int(source[y0 + x1 + channel])
                            + Int(source[y1 + x0 + channel]) + Int(source[y1 + x1 + channel])
                        out[o + channel] = UInt8((sum + 2) / 4)
                    }
                    out[o + 3] = 255
                }
            }
        }
        return Frame(bytes: bytes, width: UInt32(outWidth), height: UInt32(outHeight), rowStride: UInt32(outWidth * 4))
    }

    private static func base(_ pointer: UnsafeRawPointer) -> UnsafePointer<UInt8> {
        pointer.assumingMemoryBound(to: UInt8.self)
    }
}
#endif
