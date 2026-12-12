import AppKit
import CoreText
import SwiftUI

// =============================================================================
//  The DoBetter skin. Colors and type come from the locked design system in
//  DoBetter design system: navy, bright blue, gold, and Sora.
//  Everything visual in the app reads from here so a retint is a one-file job.
// =============================================================================

enum Theme {

    // MARK: Palette

    /// The darkest ground, the window itself (dobetter.plus canvas).
    static let canvas = Color(hex: 0x04112A)
    /// One step up: meters, text boxes, the Copilot note.
    static let surface = Color(hex: 0x0A2A5C)
    /// Brand navy and bright blue, the gradient pair.
    static let navy = Color(hex: 0x08488F)
    static let blue = Color(hex: 0x1666BA)
    /// The lighter blue tints the site uses for "Do" and "Better".
    static let lightBlue = Color(hex: 0x5FAAF5)
    /// The single accent. Gold is for the one thing that matters on screen.
    static let gold = Color(hex: 0xFCBC04)
    /// Text on a gold ground.
    static let goldInk = Color(hex: 0x061A3C)
    /// Body text and quieter text.
    static let ink = Color(hex: 0xE8EFFB)
    static let inkSoft = Color(hex: 0x97B3DB)
    /// Hairlines.
    static let line = Color(hex: 0xCFE0FA).opacity(0.14)
    /// Recording red, the only non-brand color on the main window.
    static let stop = Color(hex: 0xD83A3A)

    static let brandGradient = LinearGradient(
        colors: [navy, blue], startPoint: .leading, endPoint: .trailing
    )

    // MARK: Type

    /// Sora, bundled with the app. Falls back to the system face if the file is missing.
    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        let name: String
        switch weight {
        case .thin: name = "Sora-Thin"
        case .ultraLight: name = "Sora-ExtraLight"
        case .light: name = "Sora-Light"
        case .medium: name = "Sora-Medium"
        case .semibold: name = "Sora-SemiBold"
        case .bold: name = "Sora-Bold"
        case .heavy, .black: name = "Sora-ExtraBold"
        default: name = "Sora-Regular"
        }
        if NSFont(name: name, size: size) != nil {
            return .custom(name, size: size)
        }
        return .system(size: size, weight: weight)
    }

    /// Registers the Sora files copied into the app bundle by build.sh. Safe to call when
    /// the font is already installed on the Mac; duplicates are simply skipped.
    static func registerFonts() {
        guard let folder = Bundle.main.resourceURL?.appendingPathComponent("Fonts"),
              let files = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil
              ) else { return }
        for file in files where file.pathExtension.lowercased() == "ttf" {
            CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil)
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

// MARK: - Controls in the skin

/// The one big button. Gold when it is the thing to press, red while a meeting is on.
struct BrandButtonStyle: ButtonStyle {
    var fill: Color = Theme.gold
    var label: Color = Theme.goldInk

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.font(15, .semibold))
            .foregroundStyle(label)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(fill.opacity(configuration.isPressed ? 0.82 : 1))
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
    }
}

/// Quiet secondary buttons: a hairline and soft ink, nothing that competes with gold.
struct QuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.font(12, .medium))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Theme.surface.opacity(configuration.isPressed ? 1 : 0.7))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Theme.line, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Rectangle())
    }
}

/// A square check box that lights gold when on.
struct BrandToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(configuration.isOn ? Theme.gold : Theme.surface)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .strokeBorder(configuration.isOn ? Theme.gold : Theme.inkSoft.opacity(0.5),
                                      lineWidth: 1)
                    if configuration.isOn {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9, weight: .heavy))
                            .foregroundStyle(Theme.goldInk)
                    }
                }
                .frame(width: 15, height: 15)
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

/// The "Who is this with?" box, on the surface color with a hairline.
struct BrandTextFieldStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .font(Theme.font(13))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Theme.surface.opacity(0.6))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Theme.line, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

/// The "+" lifted from the DoBetter logo, used as a small mark beside the title.
struct PlusMark: View {
    var size: CGFloat = 14
    var color: Color = Theme.gold

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 1)
                .fill(color)
                .frame(width: size, height: size * 0.28)
            RoundedRectangle(cornerRadius: 1)
                .fill(color)
                .frame(width: size * 0.28, height: size)
        }
        .frame(width: size, height: size)
    }
}
