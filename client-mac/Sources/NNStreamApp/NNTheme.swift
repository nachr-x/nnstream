import AppKit
import SwiftUI

extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}

enum AppTheme: String, CaseIterable, Identifiable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    var id: String { rawValue }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// Semantic design tokens matching the Obsidian Dark & Alabaster Light macOS Pro aesthetic.
struct NNTheme {
    let colorScheme: ColorScheme

    var isDark: Bool { colorScheme == .dark }

    var canvas: Color {
        isDark ? Color(hex: 0x0C0E13) : Color(hex: 0xF4F6F9)
    }

    var sidebarTint: Color {
        isDark ? Color(hex: 0x12151C, opacity: 0.85) : Color(hex: 0xECEFF4, opacity: 0.78)
    }

    var card: Color {
        isDark ? Color(hex: 0x161A23) : Color(hex: 0xFFFFFF)
    }

    var cardElevated: Color {
        isDark ? Color(hex: 0x1D222D) : Color(hex: 0xFFFFFF)
    }

    var controlWell: Color {
        isDark ? Color(hex: 0x0F1218) : Color(hex: 0xF1F5F9)
    }

    var borderSubtle: Color {
        isDark ? Color.white.opacity(0.09) : Color(hex: 0x0F172A, opacity: 0.08)
    }

    var borderStrong: Color {
        isDark ? Color.white.opacity(0.14) : Color(hex: 0x0F172A, opacity: 0.13)
    }

    var divider: Color {
        isDark ? Color.white.opacity(0.06) : Color(hex: 0x0F172A, opacity: 0.06)
    }

    var childIndentLine: Color {
        isDark ? Color.white.opacity(0.11) : Color(hex: 0x0F172A, opacity: 0.12)
    }

    var topHighlight: Color {
        isDark ? Color.white.opacity(0.06) : .clear
    }

    var inkPrimary: Color {
        isDark ? Color(hex: 0xF1F5F9) : Color(hex: 0x0F172A)
    }

    var inkSecondary: Color {
        isDark ? Color(hex: 0x94A3B8) : Color(hex: 0x475569)
    }

    var inkMuted: Color {
        Color(hex: 0x64748B)
    }

    var accent: Color {
        Color(hex: 0x2563EB)
    }

    var accentBright: Color {
        isDark ? Color(hex: 0x3B82F6) : Color(hex: 0x2563EB)
    }

    var accentHover: Color {
        isDark ? Color(hex: 0x3B82F6) : Color(hex: 0x1D4ED8)
    }

    var selectedFill: Color {
        isDark ? Color(hex: 0x2563EB, opacity: 0.16) : Color(hex: 0x2563EB, opacity: 0.10)
    }

    var selectedBorder: Color {
        isDark ? Color(hex: 0x3B82F6, opacity: 0.42) : Color(hex: 0x3B82F6, opacity: 0.35)
    }

    var onlineDot: Color {
        isDark ? Color(hex: 0x22C55E) : Color(hex: 0x16A34A)
    }

    var onlinePillBg: Color {
        isDark ? Color(hex: 0x0F291E) : Color(hex: 0xECFDF5)
    }

    var onlinePillBorder: Color {
        isDark ? Color(hex: 0x22C55E, opacity: 0.28) : Color(hex: 0xA7F3D0)
    }

    var onlinePillText: Color {
        isDark ? Color(hex: 0x4ADE80) : Color(hex: 0x15803D)
    }

    var offlineDot: Color {
        isDark ? Color(hex: 0x64748B) : Color(hex: 0x94A3B8)
    }

    var segmentedActiveBg: Color {
        isDark ? Color(hex: 0x2563EB) : Color(hex: 0xFFFFFF)
    }

    var segmentedActiveText: Color {
        isDark ? Color.white : Color(hex: 0x2563EB)
    }

    var segmentedActiveShadow: Color {
        isDark ? Color.black.opacity(0.25) : Color(hex: 0x0F172A, opacity: 0.10)
    }

    var cardShadow: Color {
        isDark ? Color.black.opacity(0.26) : Color(hex: 0x0F172A, opacity: 0.05)
    }

    var sheetFooterBg: Color {
        isDark ? Color(hex: 0x12151C) : Color(hex: 0xF8FAFC)
    }

    var heroGlowPrimary: Color {
        isDark ? Color(hex: 0x3B82F6, opacity: 0.11) : Color(hex: 0x3B82F6, opacity: 0.06)
    }

    var heroGlowSecondary: Color {
        isDark ? Color(hex: 0x22C55E, opacity: 0.05) : .clear
    }

    var secondaryButtonBg: Color {
        isDark ? Color(hex: 0x1D222D, opacity: 0.90) : Color(hex: 0xFFFFFF)
    }

    var secondaryButtonPressedBg: Color {
        isDark ? Color(hex: 0x272C38) : Color(hex: 0xF1F5F9)
    }

    var secondaryButtonBorder: Color {
        isDark ? Color.white.opacity(0.09) : Color(hex: 0x0F172A, opacity: 0.12)
    }
}

/// Native macOS translucent sidebar vibrancy adapting automatically to Light & Dark Mode.
struct SidebarVibrancyBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = .sidebar
        nsView.blendingMode = .behindWindow
        nsView.state = .followsWindowActiveState
    }
}

/// Elevated rounded card with hairline border, optional Hero ambient glow, and adaptive shadow.
struct NNCard<Content: View>: View {
    let theme: NNTheme
    var isHero: Bool = false
    var padding: EdgeInsets = EdgeInsets(top: 16, leading: 20, bottom: 16, trailing: 20)
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content()
            .padding(padding)
            .background(
                ZStack {
                    shape.fill(theme.card)
                    if isHero {
                        RadialGradient(
                            colors: [theme.heroGlowPrimary, .clear],
                            center: UnitPoint(x: 0.16, y: 0.0),
                            startRadius: 10,
                            endRadius: 360
                        )
                        if theme.isDark {
                            RadialGradient(
                                colors: [theme.heroGlowSecondary, .clear],
                                center: UnitPoint(x: 0.90, y: 1.0),
                                startRadius: 10,
                                endRadius: 280
                            )
                        }
                    }
                }
                .clipShape(shape)
            )
            .overlay(
                shape
                    .strokeBorder(theme.borderSubtle, lineWidth: 1)
            )
            .overlay(
                Group {
                    if theme.isDark {
                        shape
                            .inset(by: 0.5)
                            .stroke(
                                LinearGradient(
                                    colors: [theme.topHighlight, .clear],
                                    startPoint: .top,
                                    endPoint: .center
                                ),
                                lineWidth: 1
                            )
                    }
                }
            )
            .shadow(color: theme.cardShadow, radius: theme.isDark ? 10 : 8, x: 0, y: theme.isDark ? 4 : 2)
    }
}

struct NNSegmentedOption<Value: Hashable>: Identifiable {
    let value: Value
    let label: String
    var id: Value { value }
}

/// Recessed segmented pill control matching the Light/Dark Design Tokens without `@State`.
struct NNSegmentedControl<Value: Hashable>: View {
    let theme: NNTheme
    let options: [NNSegmentedOption<Value>]
    @Binding var selection: Value
    var equalWidth: Bool = false
    var useMonospacedFont: Bool = true

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let isSelected = (selection == option.value)
                Button {
                    selection = option.value
                } label: {
                    Text(option.label)
                        .font(
                            useMonospacedFont
                                ? .system(size: 11.5, weight: isSelected ? .semibold : .medium, design: .monospaced)
                                : .system(size: 11.5, weight: isSelected ? .semibold : .medium)
                        )
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? theme.segmentedActiveText : theme.inkSecondary)
                        .frame(maxWidth: equalWidth ? .infinity : nil)
                        .padding(.horizontal, equalWidth ? 6 : 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? theme.segmentedActiveBg : .clear)
                                .shadow(
                                    color: isSelected ? theme.segmentedActiveShadow : .clear,
                                    radius: 2,
                                    x: 0,
                                    y: 1
                                )
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.controlWell)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.borderSubtle, lineWidth: 1)
        )
    }
}

struct NNPrimaryButtonStyle: ButtonStyle {
    let theme: NNTheme
    var isDisabled: Bool = false
    var verticalPadding: CGFloat = 9
    var cornerRadius: CGFloat = 9

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color.white.opacity(isDisabled ? 0.65 : 1.0))
            .padding(.horizontal, 14)
            .padding(.vertical, verticalPadding)
            .background(
                shape.fill(
                    isDisabled
                        ? theme.accent.opacity(0.45)
                        : (configuration.isPressed ? theme.accentHover : theme.accent)
                )
            )
            .overlay(
                shape.strokeBorder(
                    theme.isDark ? Color(hex: 0x3B82F6, opacity: 0.45) : Color(hex: 0x1D4ED8, opacity: 0.35),
                    lineWidth: 1
                )
            )
            .shadow(
                color: isDisabled ? .clear : Color(hex: 0x2563EB, opacity: theme.isDark ? 0.28 : 0.22),
                radius: 6,
                x: 0,
                y: 2
            )
            .scaleEffect(configuration.isPressed && !isDisabled ? 0.985 : 1.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct NNSecondaryButtonStyle: ButtonStyle {
    let theme: NNTheme
    var isDisabled: Bool = false
    var verticalPadding: CGFloat = 6
    var horizontalPadding: CGFloat = 10
    var cornerRadius: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(isDisabled ? theme.inkMuted.opacity(0.6) : theme.inkPrimary)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(
                shape.fill(
                    configuration.isPressed && !isDisabled
                        ? theme.secondaryButtonPressedBg
                        : theme.secondaryButtonBg
                )
            )
            .overlay(
                shape.strokeBorder(theme.secondaryButtonBorder, lineWidth: 1)
            )
            .shadow(
                color: theme.isDark ? .clear : Color(hex: 0x0F172A, opacity: 0.04),
                radius: 1.5,
                x: 0,
                y: 1
            )
            .opacity(isDisabled ? 0.6 : 1.0)
    }
}

/// Clean macOS toggle row with SF Symbol, title, non-truncating subtitle, and native Switch.
struct NNSwitchRow<Badge: View>: View {
    let theme: NNTheme
    let icon: String
    let title: String
    let subtitle: String
    @Binding var isOn: Bool
    var isIndentedChild: Bool = false
    var isDisabled: Bool = false
    @ViewBuilder let badge: () -> Badge

    init(
        theme: NNTheme,
        icon: String,
        title: String,
        subtitle: String,
        isOn: Binding<Bool>,
        isIndentedChild: Bool = false,
        isDisabled: Bool = false,
        @ViewBuilder badge: @escaping () -> Badge = { EmptyView() }
    ) {
        self.theme = theme
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self._isOn = isOn
        self.isIndentedChild = isIndentedChild
        self.isDisabled = isDisabled
        self.badge = badge
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: isIndentedChild ? 13 : 14, weight: .medium))
                .foregroundStyle(theme.inkSecondary)
                .frame(width: 18, height: 18)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.inkPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                badge()
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(theme.accent)
                .disabled(isDisabled)
                .padding(.top, 1)
        }
        .opacity(isDisabled ? 0.5 : 1.0)
        .contentShape(Rectangle())
    }
}
