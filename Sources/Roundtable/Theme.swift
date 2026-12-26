import SwiftUI
import RoundtableCore

private func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) {
        let v = $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        return NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    })
}

/// One color per speaker, for their name, plus one for what needs you. Everything else is the system's.
private let nameColors: [Color] = [
    adaptive(0x2F5597, 0x8FB0E8), adaptive(0xA0431F, 0xE59A78), adaptive(0x87326B, 0xD995C0),
    adaptive(0x6B5A10, 0xCDB765), adaptive(0x5B4698, 0xB3A2E3), adaptive(0x1E6B6B, 0x7CC4C2),
]

extension Color {
    static let attention = adaptive(0xA34A00, 0xF0A050)
    static let chat = adaptive(0xFFFFFF, 0x1C1C1E)
    static let bubble = adaptive(0xECECEE, 0x2C2C2F)
    static let quote = adaptive(0xDDDDE1, 0x3B3B3F)
    static let mine = Color(nsColor: NSColor(srgbRed: 0.043, green: 0.404, blue: 0.816, alpha: 1))
    static let hairline = adaptive(0xD9D9DC, 0x3A3A3D)
    static let initial = adaptive(0xFFFFFF, 0x1C1C1E)
}

extension Agent { var color: Color { nameColors[abs(colorIndex) % nameColors.count] } }
