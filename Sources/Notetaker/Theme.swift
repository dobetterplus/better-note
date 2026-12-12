import AppKit
import CoreText
import SwiftUI

// The DoBetter Mac app look (locked 12/11/2026): ~/Projects/DoBetter Site/brand/mac-app-DESIGN.md.
// Blue gradient rail, light or dark content following the system, Sora type, gold only as a small accent.

enum Theme {
    /// A color that switches with the system appearance (light value, dark value).
    static func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: dynNS(light, dark))
    }
    static func dynNS(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let v = isDark ? dark : light
            return NSColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                           blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        }
    }

    // Content area (spec table, light | dark).
    static let canvas = dyn(0xF1F4F9, 0x191D24)      // window background
    static let bar = dyn(0xFFFFFF, 0x191D24)         // top bar
    static let surface = dyn(0xFFFFFF, 0x191D24)     // card
    static let cardEdge = dyn(0xD4DDE9, 0x353E4A)
    static let line = dyn(0xE8EEF6, 0x353E4A)        // row dividers
    static let barLine = dyn(0xDCE3EE, 0x353E4A)
    static let field = dyn(0xFFFFFF, 0x242B35)
    static let fieldEdge = dyn(0xCBD6E6, 0x536278)
    static let ink = dyn(0x0B192C, 0xF5F8FF)
    static let inkSoft = dyn(0x475870, 0xC2CCDA)     // secondary text
    static let muted = dyn(0x64748B, 0xAFBDD0)
    static let icon = dyn(0x687A93, 0xB6C6DA)
    static let wash = dyn(0xF5F8FD, 0x252C36)        // hover
    static let tint = dyn(0xE8F1FC, 0x203D5E)        // badges, icon hover, picked tiles
    static let accent = dyn(0x08488F, 0x9CCBF7)      // links and accent text
    static let focus = dyn(0x1666BA, 0x9CCBF7)
    static let buttonFill = dyn(0x08488F, 0x1666BA)
    static let buttonEdge = dyn(0x063C78, 0x9CCBF7).opacity(1)
    static let titleDo = dyn(0x08488F, 0x9CCBF7)
    static let titleBetter = dyn(0x1666BA, 0x5FAAF5)

    static let lightBlue = Color(hex: 0x5FAAF5)
    static let navy = Color(hex: 0x08488F)
    static let blue = Color(hex: 0x1666BA)
    /// Gold: the "+" and small highlights only.
    static let gold = Color(hex: 0xFCBC04)
    static let goldInk = Color(hex: 0x061A3C)
    /// Recording red, a function color (never orange).
    static let stop = Color(hex: 0xD83A3A)

    static let canvasNS = dynNS(0xF1F4F9, 0x191D24)

    /// Rail gradient, 172 degrees (nearly top to bottom).
    static func rail(dark: Bool, horizontal: Bool = false) -> LinearGradient {
        let stops: [Gradient.Stop] = dark
            ? [.init(color: Color(hex: 0x1A64B3), location: 0), .init(color: Color(hex: 0x0A4A92), location: 0.30),
               .init(color: Color(hex: 0x073A73), location: 0.60), .init(color: Color(hex: 0x03193A), location: 1)]
            : [.init(color: Color(hex: 0x2479CF), location: 0), .init(color: Color(hex: 0x0D55A3), location: 0.30),
               .init(color: Color(hex: 0x08488F), location: 0.55), .init(color: Color(hex: 0x052F62), location: 1)]
        if horizontal {
            return LinearGradient(stops: stops, startPoint: UnitPoint(x: 0, y: 0.3), endPoint: UnitPoint(x: 1, y: 0.7))
        }
        return LinearGradient(stops: stops, startPoint: UnitPoint(x: 0.43, y: 0), endPoint: UnitPoint(x: 0.57, y: 1))
    }

    /// Snapshot mode only: draws stand-in traffic lights (the real window has the real ones).
    nonisolated(unsafe) static var drawFakeLights = false

    /// Sora, bundled with the app. Falls back to the system face if the file is missing.
    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        let name: String
        switch weight {
        case .light, .thin, .ultraLight: name = "Sora-Light"
        case .medium: name = "Sora-Medium"
        case .semibold: name = "Sora-SemiBold"
        case .bold, .heavy, .black: name = "Sora-Bold"
        default: name = "Sora-Regular"
        }
        if NSFont(name: name, size: size) != nil { return .custom(name, size: size) }
        return .system(size: size, weight: weight)
    }

    /// Registers the Sora files build.sh copies into the app. Harmless if Sora is already installed.
    static func registerFonts() {
        guard let folder = Bundle.main.resourceURL?.appendingPathComponent("Fonts"),
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return }
        for file in files where file.pathExtension.lowercased() == "ttf" {
            CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil)
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

/// The real DoBetter logo, drawn from the SVG at 18 px tall. `onDarkGround` forces the light-letter
/// colors (used on the blue header band in either appearance).
struct DoBetterLogo: View {
    @Environment(\.colorScheme) private var scheme
    var onDarkGround = false
    private static let lightImage = NSImage(data: Data(LogoSVG.light.utf8))
    private static let darkImage = NSImage(data: Data(LogoSVG.dark.utf8))

    var body: some View {
        if let image = (onDarkGround || scheme == .dark) ? Self.darkImage : Self.lightImage {
            Image(nsImage: image).resizable().interpolation(.high).aspectRatio(7993.0 / 1269.0, contentMode: .fit)
                .frame(width: 113, height: 18)
                .accessibilityLabel("DoBetter")
        }
    }
}

/// The primary button: navy fill, hairline edge, 10 px corners. Red when it is the destructive one.
struct BrandButtonStyle: ButtonStyle {
    var fill: Color? = nil
    var label: Color = .white
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        let base = fill ?? Theme.buttonFill
        let edge: Color = fill != nil ? fill!.opacity(0.7) : (scheme == .dark ? Color(hex: 0x9CCBF7).opacity(0.28) : Color(hex: 0x063C78))
        configuration.label
            .font(Theme.font(14, .semibold))
            .foregroundStyle(label)
            .padding(.horizontal, 20)
            .frame(minHeight: 40)
            .background(base.opacity(configuration.isPressed ? 0.85 : 1))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(edge, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .shadow(color: .black.opacity(scheme == .dark ? 0.34 : 0.18), radius: 2, y: 1)
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(Rectangle())
    }
}

/// Quiet secondary buttons: white (or dark field) with a hairline edge.
struct QuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.font(12, .medium))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 12)
            .frame(minHeight: 30)
            .background(configuration.isPressed ? Theme.tint : Theme.field)
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.fieldEdge, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Rectangle())
    }
}

/// Small icon buttons on a row (edit, delete, copy).
struct IconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(configuration.isPressed ? Theme.accent : Theme.icon)
            .frame(width: 34, height: 34)
            .background(configuration.isPressed ? Theme.tint : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
    }
}

/// A square check box that fills blue when on.
struct BrandToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(configuration.isOn ? Theme.buttonFill : Theme.field)
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(configuration.isOn ? Theme.buttonFill : Theme.fieldEdge, lineWidth: 1)
                    if configuration.isOn {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .heavy))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 18, height: 18)
                configuration.label
                    .font(Theme.font(13))
                    .foregroundStyle(Theme.ink)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.4)
    }
}

/// Text boxes: field color, hairline edge, 10 px corners.
struct BrandTextFieldStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .font(Theme.font(13))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 12)
            .frame(minHeight: 36)
            .background(Theme.field)
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.fieldEdge, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// The "+" from the DoBetter logo, a small mark beside a title.
struct PlusMark: View {
    var size: CGFloat = 13
    var color: Color = Theme.gold

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 1).fill(color).frame(width: size, height: size * 0.28)
            RoundedRectangle(cornerRadius: 1).fill(color).frame(width: size * 0.28, height: size)
        }
        .frame(width: size, height: size)
    }
}

/// A white card with a hairline edge; rows inside divide with hairlines.
struct CardStyle: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content
            .background(Theme.surface)
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.cardEdge, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: scheme == .dark ? .clear : Color(hex: 0x081830).opacity(0.05), radius: 3, y: 1)
    }
}
extension View { func card() -> some View { modifier(CardStyle()) } }

struct Hairline: View {
    var body: some View { Rectangle().fill(Theme.line).frame(height: 1) }
}


/// Small caps section label ("LEVELS", "OPTIONS").
struct SectionLabel: View {
    let text: String
    var body: some View {
        Text(text)
            .font(Theme.font(10, .semibold))
            .tracking(1.2)
            .foregroundStyle(Theme.muted)
    }
}
