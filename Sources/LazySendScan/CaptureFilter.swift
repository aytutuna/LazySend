import Foundation

/// The look of a page, chosen page by page: cleaned up as the scanner does it for `.enhanced` (colour, or gray when the page has
/// no colour left), as the camera saw it (cut out, nothing else), cleaned up in gray or in black and white, or cleaned up as a
/// whiteboard. Stored by its raw value; the first is the default and the fallback.
public enum CaptureFilter: String, CaseIterable, Codable, Sendable {
    case enhanced
    case original
    case grayscale
    case blackAndWhite
    case whiteboard

    /// The order the filters are offered in.
    public static let displayOrder: [CaptureFilter] = [.original, .enhanced, .whiteboard, .grayscale, .blackAndWhite]
}
