enum CompressionQuality: String, CaseIterable, Identifiable {
    case tiny = "Tiny"
    case veryLow = "Very Low"
    case low = "Low"
    case medium = "Medium"
    case high = "High"
    case veryHigh = "Ultra"

    var id: String { rawValue }

    /// Short side of the output in pixels. Smaller screens are not enlarged.
    var shortSide: Int {
        switch self {
        case .tiny: return 240
        case .veryLow: return 360
        case .low: return 480
        case .medium: return 540
        case .high: return 720
        case .veryHigh: return 1080
        }
    }

    var label: String { "\(shortSide)p" }
}

enum FrameRateLimit: Int, CaseIterable, Identifiable {
    case fps15 = 15
    case fps30 = 30
    case fps60 = 60

    var id: Int { rawValue }
    var label: String { "\(rawValue) fps" }
}

struct EncodeSettings: Hashable {
    var quality: CompressionQuality
    var frameRate: FrameRateLimit
}
