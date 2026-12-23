import MoonlightCore
import SwiftUI

/// The pieces every Settings tab is built from.
///
/// Hand-built rather than `Form`'s grouped style, because the design render puts
/// two columns of cards side by side and a `Form` is one column by
/// construction. The look is the same: a small uppercase header, a rounded
/// container, hairline dividers between rows.
struct SettingsCard<Content: View>: View {
    var title: String?
    var footer: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title {
                Text(title.uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .tracking(0.6)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 4)
            }
            VStack(spacing: 0) {
                content
            }
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.quaternary.opacity(0.5)))
            if let footer {
                Text(footer)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    .padding(.top, 1)
            }
        }
    }
}

/// One row inside a card: an icon, a title with an optional second line, and
/// whatever control belongs on the right.
struct SettingsRow<Trailing: View>: View {
    var icon: String?
    var title: String
    var subtitle: String?
    /// Drawn between the title and the trailing control, for the "held" tag.
    var badge: String?
    var showsDivider = true
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 11) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 14))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 20)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title)
                        if let badge {
                            Text(badge)
                                .font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let subtitle {
                        Text(subtitle)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 10)
                trailing
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            if showsDivider {
                Divider().opacity(0.5)
            }
        }
    }
}

extension SettingsRow where Trailing == EmptyView {
    init(icon: String? = nil, title: String, subtitle: String? = nil,
         badge: String? = nil, showsDivider: Bool = true) {
        self.init(icon: icon, title: title, subtitle: subtitle,
                  badge: badge, showsDivider: showsDivider) { EmptyView() }
    }
}

/// A row whose control sits on the title's line and whose second line runs the
/// full width underneath.
///
/// For the narrow column. Putting a three-key chord and a subtitle on the same
/// line at 244 points broke "Fullscreen" across two lines mid-word.
struct SettingsStackedRow<Trailing: View>: View {
    var icon: String?
    var title: String
    var subtitle: String?
    var showsDivider = true
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 9) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 18)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 9) {
                        Text(title)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 6)
                        trailing
                    }
                    if let subtitle {
                        Text(subtitle)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            if showsDivider {
                Divider().opacity(0.5)
            }
        }
    }
}

/// One key drawn as a key.
///
/// A chord written as a run of glyphs (`\u{2303}\u{2325}\u{21E7}V`) is four
/// symbols most people cannot name jammed together. One cap each is how macOS
/// draws them everywhere a shortcut is being set rather than merely listed.
struct Keycap: View {
    let label: KeycapLabel

    var body: some View {
        Group {
            switch label {
            case .text(let text):
                Text(text)
            case .symbol(let name):
                Image(systemName: name)
            }
        }
        .font(.system(size: 11, weight: .medium))
        .frame(minWidth: 16)
        .padding(.horizontal, 3)
        .padding(.vertical, 3)
        .background(.quaternary.opacity(0.9), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .strokeBorder(.quaternary))
        .fixedSize()
    }
}

/// A chord as one cap per key, in menu order, wrapping onto another line rather
/// than being clipped or pushing the buttons beside it off the row.
struct KeycapGroup: View {
    let chord: KeyChord?
    /// What to draw when there is no chord at all.
    var emptyLabel = "None"

    var body: some View {
        if let chord {
            WrappingHStack(spacing: 4, lineSpacing: 4, alignment: .trailing) {
                ForEach(Self.caps(for: chord), id: \.self) { cap in
                    Keycap(label: cap)
                }
            }
        } else {
            Text(emptyLabel)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    /// Control, Option, Shift, Command, then the key. Menu order, which is the
    /// order these are drawn in everywhere else on the system.
    static func caps(for chord: KeyChord) -> [KeycapLabel] {
        var caps: [KeycapLabel] = []
        if chord.modifiers.contains(.control) { caps.append(.text("\u{2303}")) }
        if chord.modifiers.contains(.option) { caps.append(.text("\u{2325}")) }
        if chord.modifiers.contains(.shift) { caps.append(.text("\u{21E7}")) }
        if chord.modifiers.contains(.command) { caps.append(.text("\u{2318}")) }
        caps.append(.text(KeyChord.keyName(for: chord.macKeyCode)))
        return caps
    }
}

/// Lays subviews out left to right and starts another line when the next one
/// would not fit.
///
/// SwiftUI has no flow layout, and an `HStack` in a fixed-width slot clips
/// instead of wrapping, which is how a four-modifier chord ended up cutting off
/// its own last key and the button beside it.
struct WrappingHStack: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 4
    /// Which edge short lines are pushed to.
    var alignment: HorizontalAlignment = .leading

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let lines = self.lines(of: subviews, in: width)
        let height = lines.reduce(0) { $0 + $1.height } + lineSpacing * CGFloat(max(0, lines.count - 1))
        let widest = lines.map(\.width).max() ?? 0
        return CGSize(width: min(widest, width), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for line in lines(of: subviews, in: bounds.width) {
            var x: CGFloat
            switch alignment {
            case .trailing: x = bounds.maxX - line.width
            case .center: x = bounds.minX + (bounds.width - line.width) / 2
            default: x = bounds.minX
            }
            for index in line.range {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (line.height - size.height) / 2),
                                      proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += line.height + lineSpacing
        }
    }

    private struct Line {
        var range: Range<Int>
        var width: CGFloat
        var height: CGFloat
    }

    private func lines(of subviews: Subviews, in width: CGFloat) -> [Line] {
        var lines: [Line] = []
        var start = 0
        var lineWidth: CGFloat = 0
        var lineHeight: CGFloat = 0

        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let advance = lineWidth == 0 ? size.width : lineWidth + spacing + size.width
            if advance > width, index > start {
                lines.append(Line(range: start..<index, width: lineWidth, height: lineHeight))
                start = index
                lineWidth = size.width
                lineHeight = size.height
            } else {
                lineWidth = advance
                lineHeight = max(lineHeight, size.height)
            }
        }
        if start < subviews.count {
            lines.append(Line(range: start..<subviews.count, width: lineWidth, height: lineHeight))
        }
        return lines
    }
}
