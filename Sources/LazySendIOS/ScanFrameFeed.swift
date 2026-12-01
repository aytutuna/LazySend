#if os(iOS)
import AVFoundation
import LazySendScan
import os

private let feedLog = Logger(subsystem: "LazySend", category: "ScanFrameFeed")

/// The camera's live frames for the page outline: each BGRA frame of the video output goes to the Rust scanner (made small,
/// searched whole by the corner model and followed by the tracker) from a queue of its own, so a model run never holds up the
/// frames behind it. Frames that come sooner than the tracker wants one after the last searched are passed over before their bytes
/// are copied, and so are frames that come while one is still being worked on. The model sees the frame turned upright and the
/// outline comes back in the frame as the sensor gives it, since it is drawn there.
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
        guard wanted, (try? live.due(timestampMs: ms, warm: warm)) == true, let frame = ScanFrameFeed.copy(pixels) else { return }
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

    private struct Frame {
        let bytes: Data
        let width: UInt32
        let height: UInt32
        let rowStride: UInt32
    }

    /// The frame's bytes as they are, rows and all; nil when it is not a BGRA frame. The camera's buffer is not kept.
    private static func copy(_ pixelBuffer: CVPixelBuffer) -> Frame? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        return Frame(bytes: Data(bytes: base, count: bytesPerRow * height), width: UInt32(width), height: UInt32(height),
                     rowStride: UInt32(bytesPerRow))
    }
}
#endif
