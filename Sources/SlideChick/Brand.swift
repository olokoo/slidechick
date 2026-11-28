import AppKit
import SwiftUI

/// SlideChick's colours, lettering and the chick itself, for the app's own windows.
enum Brand {
    static let yolkNS = NSColor(srgbRed: 1, green: 0.824, blue: 0.247, alpha: 1)
    static let nightNS = NSColor(srgbRed: 0.118, green: 0.106, blue: 0.227, alpha: 1)
    static let yolk = Color(nsColor: yolkNS)
    static let night = Color(nsColor: nightNS)
    static let pale = Color(red: 1, green: 0.953, blue: 0.722)
    static let beak = Color(red: 1, green: 0.478, blue: 0.102)
    static let cheek = Color(red: 1, green: 0.62, blue: 0.502)
    static let wing = Color(red: 0.949, green: 0.718, blue: 0.02)
    static let good = Color(red: 0.18, green: 0.62, blue: 0.357)

    private static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light })
    }
    /// What a selected or switched-on thing is filled with: night in light mode, yolk in dark.
    static let accent = dynamic(light: nightNS, dark: yolkNS)
    /// What sits on top of `accent`.
    static let onAccent = dynamic(light: yolkNS, dark: nightNS)
    static let hairline = Color.primary.opacity(0.1)
    /// Where the ways to chip in are listed. One address, so the services behind it can change.
    static let supportURL = URL(string: "https://slidechick.com/#support")!

    /// The rounded face used for the name and headings.
    static func display(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }
}

/// The app icon: the chick's head in profile on a yolk tile.
struct ChickIcon: View {
    var size: CGFloat = 36

    var body: some View {
        Canvas { context, canvas in
            context.scaleBy(x: canvas.width / 220, y: canvas.height / 220)
            context.fill(Path(roundedRect: CGRect(x: 0, y: 0, width: 220, height: 220), cornerRadius: 50, style: .continuous),
                         with: .color(Brand.yolk))
            var tuft = Path()
            tuft.move(to: CGPoint(x: 84, y: 52))
            tuft.addQuadCurve(to: CGPoint(x: 93, y: 27), control: CGPoint(x: 79, y: 32))
            tuft.addQuadCurve(to: CGPoint(x: 99, y: 47), control: CGPoint(x: 91, y: 41))
            tuft.addQuadCurve(to: CGPoint(x: 118, y: 37), control: CGPoint(x: 108, y: 33))
            tuft.addQuadCurve(to: CGPoint(x: 108, y: 56), control: CGPoint(x: 108, y: 45))
            tuft.closeSubpath()
            context.fill(tuft, with: .color(Brand.pale))
            context.fill(Path(ellipseIn: CGRect(x: 24, y: 48, width: 148, height: 148)), with: .color(Brand.pale))
            context.fill(Path(ellipseIn: CGRect(x: 95, y: 127, width: 26, height: 26)), with: .color(Brand.cheek))
            context.fill(Path(ellipseIn: CGRect(x: 115, y: 91, width: 22, height: 22)), with: .color(Brand.night))
            context.fill(Path(ellipseIn: CGRect(x: 126.3, y: 95.3, width: 6.4, height: 6.4)), with: .color(.white))
            var beak = Path()
            beak.move(to: CGPoint(x: 166, y: 105))
            beak.addLine(to: CGPoint(x: 205, y: 121))
            beak.addLine(to: CGPoint(x: 166, y: 138))
            beak.closeSubpath()
            context.fill(beak, with: .color(Brand.beak))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The whole chick, leaning into a slide. Drawn for a yolk background.
struct ChickMascot: View {
    var width: CGFloat = 220

    var body: some View {
        Canvas { context, canvas in
            context.scaleBy(x: canvas.width / 240, y: canvas.height / 200)
            var lines = Path()
            for (y, from, to) in [(96.0, 14.0, 58.0), (122.0, 4.0, 62.0), (148.0, 22.0, 62.0)] {
                lines.move(to: CGPoint(x: from, y: y))
                lines.addLine(to: CGPoint(x: to, y: y))
            }
            context.stroke(lines, with: .color(Brand.night), style: StrokeStyle(lineWidth: 7, lineCap: .round))

            // The chick leans forward by 7 degrees about its middle.
            context.translateBy(x: 130, y: 110)
            context.rotate(by: .degrees(7))
            context.translateBy(x: -130, y: -110)
            var tuft = Path()
            tuft.move(to: CGPoint(x: 124, y: 30))
            tuft.addQuadCurve(to: CGPoint(x: 132, y: 10), control: CGPoint(x: 120, y: 14))
            tuft.addQuadCurve(to: CGPoint(x: 137, y: 27), control: CGPoint(x: 130, y: 22))
            tuft.addQuadCurve(to: CGPoint(x: 153, y: 18), control: CGPoint(x: 144, y: 15))
            tuft.addQuadCurve(to: CGPoint(x: 144, y: 35), control: CGPoint(x: 144, y: 25))
            tuft.closeSubpath()
            context.fill(tuft, with: .color(Brand.pale))
            context.fill(Path(ellipseIn: CGRect(x: 56, y: 68, width: 124, height: 108)), with: .color(Brand.pale))
            context.fill(Path(ellipseIn: CGRect(x: 94, y: 30, width: 84, height: 84)), with: .color(Brand.pale))
            var wing = context
            wing.translateBy(x: 100, y: 126)
            wing.rotate(by: .degrees(-18))
            wing.fill(Path(ellipseIn: CGRect(x: -27, y: -18, width: 54, height: 36)), with: .color(Brand.wing))
            context.fill(Path(ellipseIn: CGRect(x: 144, y: 60, width: 12, height: 12)), with: .color(Brand.night))
            context.fill(Path(ellipseIn: CGRect(x: 150, y: 62, width: 4, height: 4)), with: .color(.white))
            context.fill(Path(ellipseIn: CGRect(x: 126, y: 78, width: 16, height: 16)), with: .color(Brand.cheek))
            var beak = Path()
            beak.move(to: CGPoint(x: 174, y: 70))
            beak.addLine(to: CGPoint(x: 200, y: 79))
            beak.addLine(to: CGPoint(x: 174, y: 89))
            beak.closeSubpath()
            context.fill(beak, with: .color(Brand.beak))
            var feet = Path()
            for x in [102.0, 134.0] {
                feet.move(to: CGPoint(x: x, y: 172))
                feet.addLine(to: CGPoint(x: x, y: 186))
                feet.move(to: CGPoint(x: x - 9, y: 186))
                feet.addLine(to: CGPoint(x: x + 9, y: 186))
            }
            context.stroke(feet, with: .color(Brand.beak), style: StrokeStyle(lineWidth: 6, lineCap: .round))
        }
        .frame(width: width, height: width * 200 / 240)
        .accessibilityHidden(true)
    }
}

// MARK: Controls

/// A switch in the brand's colours.
struct ChickToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 16) {
            configuration.label
            Spacer(minLength: 0)
            Capsule()
                .fill(configuration.isOn ? Brand.accent : Color.primary.opacity(0.16))
                .frame(width: 40, height: 24)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle().fill(configuration.isOn ? Brand.onAccent : Color.white)
                        .frame(width: 20, height: 20).padding(2)
                        .shadow(color: .black.opacity(0.15), radius: 1, y: 0.5)
                }
                .animation(.easeOut(duration: 0.15), value: configuration.isOn)
        }
        .contentShape(Rectangle())
        .onTapGesture { configuration.isOn.toggle() }
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// A title with a line of explanation under it.
struct SettingLabel: View {
    let title: String
    var detail: String?

    init(_ title: String, _ detail: String? = nil) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 14, weight: .semibold))
            if let detail {
                Text(detail).font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A row of choices, one of them picked.
struct Segments<Value: Hashable>: View {
    let options: [(title: String, value: Value)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let on = option.value == selection
                Text(option.title)
                    .font(.system(size: 13, weight: on ? .semibold : .regular))
                    .foregroundStyle(on ? Brand.onAccent : Color.primary)
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(on ? Brand.accent : Color.clear))
                    .contentShape(Rectangle())
                    .onTapGesture { selection = option.value }
                    .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Brand.hairline))
    }
}

struct ChickButtonStyle: ButtonStyle {
    var primary = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(primary ? Brand.onAccent : Color.primary)
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(primary ? Brand.accent : Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(primary ? Color.clear : Color.primary.opacity(0.22)))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .fixedSize()
    }
}
