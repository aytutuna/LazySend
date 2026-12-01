import Foundation

/// What the tracker saw in a frame: the page's outline (corners as shares of the frame, 0...1, x to the right and y down), nil
/// when no page is in view; how steady it is; the frame's time; and the shutter's decision: take the photo now (`shouldCapture`,
/// once per page held still on a sharp, lit frame), how the frame was judged (`quality`), how the page sits in the frame
/// (`placement`) and whether a blurred page has waited long enough to suggest the shutter (`suggestsShutter`).
public struct LiveQuadUpdate: Equatable, Sendable {
    public let outline: Quad?
    public let state: CaptureState
    public let progress: Double
    public let timestampMs: Double
    /// The page holds still now (the outline is drawn green): `.steadying`, or `.captured` while the page stays where it held
    /// still. For the outline's colour only: the automatic shutter follows `shouldCapture`.
    public let isSteady: Bool
    public let shouldCapture: Bool
    public let quality: CaptureQuality
    public let placement: CapturePlacement
    public let suggestsShutter: Bool

    public init(outline: Quad?, state: CaptureState, progress: Double, timestampMs: Double, isSteady: Bool? = nil,
                shouldCapture: Bool = false, quality: CaptureQuality = .good, placement: CapturePlacement = .fine,
                suggestsShutter: Bool = false) {
        self.outline = outline
        self.state = state
        self.progress = progress
        self.timestampMs = timestampMs
        self.isSteady = isSteady ?? (state == .steadying)
        self.shouldCapture = shouldCapture
        self.quality = quality
        self.placement = placement
        self.suggestsShutter = suggestsShutter
    }
}
