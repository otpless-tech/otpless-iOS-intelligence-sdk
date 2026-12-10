import SwiftUI

/// Status colours shared with the Android sample app.
enum StatusTone {
    case good, warn, bad, neutral

    var color: Color {
        switch self {
        case .good: return Color(hex: 0x2E7D32)
        case .warn: return Color(hex: 0xB26A00)
        case .bad: return Color(hex: 0xC62828)
        case .neutral: return .secondary
        }
    }

    var background: Color {
        switch self {
        case .neutral: return Color(.secondarySystemFill)
        default: return color.opacity(0.15)
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}
