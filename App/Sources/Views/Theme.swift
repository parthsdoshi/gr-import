import SwiftUI

/// The "darkroom" look from docs/mock.html: graphite surfaces, warm off-white text and one
/// signal-orange accent for what needs attention. Camera readouts use a monospaced face.
enum Theme {
    static let bg = Color(hex: 0x0D0D0E)
    static let surface = Color(hex: 0x18181A)
    static let surface2 = Color(hex: 0x222225)
    static let line = Color(hex: 0x2C2C30)
    static let text = Color(hex: 0xEEEBE5)
    static let text2 = Color(hex: 0x9A968F)
    static let text3 = Color(hex: 0x625F5A)
    static let accent = Color(hex: 0xFF6B2C)
    static let hot = Color(hex: 0xFFB23E)
    static let cold = Color(hex: 0x6FA8FF)
    static let ok = Color(hex: 0x7FD49A)
    static let warnSurface = Color(hex: 0x1D1611)
    static let warnLine = Color(hex: 0x5A3A1F)

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: 1)
    }
}

/// A rounded surface card.
struct CardBackground: ViewModifier {
    var border: Color = Theme.line
    var fill: Color = Theme.surface
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(border, lineWidth: 1))
    }
}

extension View {
    func card(border: Color = Theme.line, fill: Color = Theme.surface) -> some View {
        modifier(CardBackground(border: border, fill: fill))
    }
}

/// Small caps section label ("ON THE CAMERA").
struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 12, weight: .semibold))
            .kerning(0.8)
            .foregroundStyle(Theme.text2)
            .padding(.horizontal, 4)
            .padding(.top, 14)
    }
}

/// The big orange (or graphite) button pinned to the bottom of a screen.
struct DockButtonStyle: ButtonStyle {
    var primary: Bool = true
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 17, weight: .bold))
            .foregroundStyle(primary ? Color(hex: 0x140700) : Theme.text)
            .padding(.horizontal, 18)
            .padding(.vertical, 15)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(primary ? Theme.accent : Theme.surface2))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

/// A filter chip ("New 142").
struct Chip: View {
    let title: String
    let count: Int?
    let on: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                if let count { Text("\(count)").fontWeight(.semibold) }
            }
            .font(.system(size: 13, weight: on ? .semibold : .regular))
            .foregroundStyle(on ? Color(hex: 0x111111) : Theme.text2)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(Capsule().fill(on ? Theme.text : Color.clear))
            .overlay(Capsule().stroke(on ? Theme.text : Theme.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}

/// Byte counts the way the mockups show them ("1.3 GB").
enum Bytes {
    static func format(_ n: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useMB, .useGB]
        return f.string(fromByteCount: n)
    }
}
