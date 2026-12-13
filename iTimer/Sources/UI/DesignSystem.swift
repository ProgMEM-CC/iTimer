import SwiftUI

/// iTimer design system.
///
/// Principles applied from the "unslop" design craft rules, aimed at Apple's
/// native Settings ▸ General ▸ Date & Time and Clock app:
///
/// • Color — semantic system colors and ONE accent (system orange, the Clock
///   app's identity color). No purple/indigo gradients, no glows, no
///   hardcoded hex colors, WCAG-compliant pairs by construction.
/// • Typography — the platform text styles at their default scales; clock
///   readouts use tabular figures so digits never jitter; restrained
///   uppercase micro-labels with real tracking.
/// • Layout — the 4 pt spacing grid; grouped inset list sections exactly like
///   iOS Settings; no nested cards, no decorative containers.
/// • Surface — default grouped-list backgrounds; no glassmorphism, no blur
///   blobs, no ad-hoc shadows.
/// • Copy — plain, specific microcopy; no hype language, no emoji labels.
/// • Motion — only standard iOS animations (toggle flips, section expands);
///   respects Reduce Motion via default behaviors.
/// • States — every control has explicit on/off/disabled/syncing states.
enum DesignSystem {

    // The accent: defaults to Apple Clock orange; Settings can retint the
    // whole app through AccentChoice (persisted, applied on every read).
    static var accent: Color {
        let raw = SharedStore.defaults.string(forKey: "itimer.accentChoice") ?? "orange"
        return (AccentChoice(rawValue: raw) ?? .orange).color
    }

    // Semantic colors only — everything adapts to light/dark automatically.
    static let success = Color.green
    static let warning = Color.yellow
    static let error = Color.red

    /// Micro-label style used above readouts ("SPOOFED TIME", "ACTUAL TIME").
    /// Untracked uppercase is slop; this uses `textCase`-style real tracking.
    static let microLabel: Font = .system(size: 13, weight: .semibold)
    static let microLabelSpacing: CGFloat = 0.8

    /// Large monospaced-digit clock readouts (tabular so digits don't shift).
    /// The hero variant grows for the "Big digits" display style.
    static let clockReadout: Font = .system(size: 34, weight: .semibold).monospacedDigit()
    static let heroClockReadout: Font = .system(size: 48, weight: .bold).monospacedDigit()
    static let compactClockReadout: Font = .system(size: 24, weight: .semibold).monospacedDigit()
    static let subReadout: Font = .system(size: 17, weight: .medium).monospacedDigit()

    /// Spacing grid: multiples of 4.
    static let grid4: CGFloat = 4
    static let grid8: CGFloat = 8
    static let grid12: CGFloat = 12
    static let grid16: CGFloat = 16
    static let grid20: CGFloat = 20
    static let grid24: CGFloat = 24
}

/// A micro-label above clock readouts.
struct MicroLabel: View {
    let text: String
    var color: Color = .secondary

    var body: some View {
        Text(text)
            .font(DesignSystem.microLabel)
            .tracking(DesignSystem.microLabelSpacing)
            .foregroundColor(color)
    }
}

/// Status badge shown in list rows and footers (e.g. "Connected", "Active").
struct StatusBadge: View {
    enum Kind {
        case positive
        case negative
        case warning
        case neutral

        var tint: Color {
            switch self {
            case .positive: return DesignSystem.success
            case .negative: return DesignSystem.error
            case .warning:  return DesignSystem.warning
            case .neutral:  return .secondary
            }
        }
    }

    let text: String
    let kind: Kind

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(kind.tint)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundColor(.primary.opacity(0.85))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule().fill(kind.tint.opacity(0.14))
        )
        .overlay(
            Capsule().strokeBorder(kind.tint.opacity(0.28), lineWidth: 1)
        )
    }
}

/// A grouped section header, styled like iOS Settings.
struct SectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.footnote)
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DesignSystem.grid16 + 4)
            .padding(.bottom, 2)
    }
}

/// A grouped section footer, styled like iOS Settings (small, secondary).
struct SectionFooter: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DesignSystem.grid16 + 4)
            .padding(.top, 2)
    }
}

/// Thin progress bar showing the second hand's sweep through the current
/// minute — a glanceable "is the clock alive" cue that also makes 0.5× and
/// 60× Time Rush instantly visible.
struct SecondsBar: View {
    /// 0…1 progress through the current minute.
    var progress: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.15))
                Capsule()
                    .fill(DesignSystem.accent)
                    .frame(width: max(3, geo.size.width * progress))
            }
        }
        .frame(height: 4)
        .accessibilityLabel("Seconds progress")
    }
}
