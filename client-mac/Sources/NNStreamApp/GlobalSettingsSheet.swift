import SwiftUI

@MainActor
final class GlobalSettingsController: ObservableObject {
    @Published var isPresented: Bool = false

    func open() {
        isPresented = true
    }

    func dismiss() {
        isPresented = false
    }
}

struct GlobalSettingsSheet: View {
    @ObservedObject var settings: GlobalSettingsController
    @ObservedObject var session: StreamSession

    @Environment(\.colorScheme) private var colorScheme

    private var theme: NNTheme { NNTheme(colorScheme: colorScheme) }
    private var l10n: L10n { session.l10n }

    private var appVersionLabel: String {
        let ver = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
        return "v\(ver)"
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 16)

            contentSection
                .padding(.horizontal, 20)
                .padding(.bottom, 18)

            hairlineDivider

            footerSection
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .background(theme.sheetFooterBg)
        }
        .frame(width: 460)
        .background(theme.card)
    }

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(theme.accent.opacity(theme.isDark ? 0.16 : 0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(theme.accent.opacity(0.22), lineWidth: 1)
                )
                .frame(width: 36, height: 36)
                .overlay(
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(theme.accentBright)
                )

            VStack(alignment: .leading, spacing: 3) {
                Text(l10n.globalSettingsTitle)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.inkPrimary)

                Text(l10n.globalSettingsSubtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button {
                settings.dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.inkSecondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(theme.controlWell))
                    .overlay(Circle().strokeBorder(theme.borderSubtle, lineWidth: 1))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
        }
    }

    private var contentSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                sectionHeader(l10n.globalSectionGeneral)

                VStack(alignment: .leading, spacing: 0) {
                    languageRow
                        .padding(.vertical, 9)

                    hairlineDivider

                    themeRow
                        .padding(.vertical, 9)

                    hairlineDivider

                    NNSwitchRow(
                        theme: theme,
                        icon: "doc.on.clipboard",
                        title: l10n.globalClipboardTitle,
                        subtitle: l10n.globalClipboardSubtitle,
                        isOn: Binding(
                            get: { session.clipboardSyncEnabled },
                            set: { session.setClipboardSyncEnabledLive($0) }
                        )
                    )
                    .padding(.vertical, 9)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                sectionHeader(l10n.globalSectionDisplay)

                VStack(alignment: .leading, spacing: 0) {
                    NNSwitchRow(
                        theme: theme,
                        icon: "gauge.with.dots.needle.67percent",
                        title: l10n.globalShowHudTitle,
                        subtitle: l10n.globalShowHudSubtitle,
                        isOn: $session.showStatsHud
                    )
                    .padding(.vertical, 9)

                    hairlineDivider

                    NNSwitchRow(
                        theme: theme,
                        icon: "arrow.up.left.and.arrow.down.right",
                        title: l10n.globalAutoFullScreenTitle,
                        subtitle: l10n.globalAutoFullScreenSubtitle,
                        isOn: $session.autoFullScreenOnConnect
                    )
                    .padding(.vertical, 9)

                    hairlineDivider

                    NNSwitchRow(
                        theme: theme,
                        icon: "aspectratio",
                        title: l10n.globalPreserveAspectTitle,
                        subtitle: l10n.globalPreserveAspectSubtitle,
                        isOn: $session.preserveAspectRatio
                    )
                    .padding(.vertical, 9)

                    hairlineDivider

                    NNSwitchRow(
                        theme: theme,
                        icon: "square.3.layers.3d",
                        title: l10n.globalTripleBufferingTitle,
                        subtitle: l10n.globalTripleBufferingSubtitle,
                        isOn: $session.tripleBufferingEnabled
                    )
                    .padding(.vertical, 9)
                }
            }
        }
    }

    private var languageRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "globe")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(theme.inkSecondary)
                .frame(width: 18, height: 18)

            Text(l10n.globalLanguageLabel)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.inkPrimary)

            Spacer(minLength: 12)

            NNSegmentedControl(
                theme: theme,
                options: [
                    NNSegmentedOption(value: AppLanguage.system, label: l10n.globalLanguageAuto),
                    NNSegmentedOption(value: AppLanguage.chinese, label: "简体中文"),
                    NNSegmentedOption(value: AppLanguage.english, label: "English"),
                ],
                selection: $session.appLanguage,
                equalWidth: true,
                useMonospacedFont: false
            )
            .frame(width: 228)
        }
    }

    private var themeRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "circle.lefthalf.filled")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(theme.inkSecondary)
                .frame(width: 18, height: 18)

            Text(l10n.globalThemeLabel)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.inkPrimary)

            Spacer(minLength: 12)

            NNSegmentedControl(
                theme: theme,
                options: [
                    NNSegmentedOption(value: AppTheme.system, label: l10n.globalThemeSystem),
                    NNSegmentedOption(value: AppTheme.light, label: l10n.globalThemeLight),
                    NNSegmentedOption(value: AppTheme.dark, label: l10n.globalThemeDark),
                ],
                selection: $session.appTheme,
                equalWidth: true,
                useMonospacedFont: false
            )
            .frame(width: 228)
        }
    }

    private var footerSection: some View {
        HStack(spacing: 12) {
            Button {
                ClientLogger.shared.openLogFile()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.inkSecondary)
                    Text(l10n.menuOpenLog)
                }
            }
            .buttonStyle(NNSecondaryButtonStyle(theme: theme, verticalPadding: 7, horizontalPadding: 12))
            .focusEffectDisabled()

            Text(appVersionLabel)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(theme.inkMuted)

            Spacer()

            Button(l10n.globalSettingsDone) {
                settings.dismiss()
            }
            .buttonStyle(NNPrimaryButtonStyle(theme: theme, verticalPadding: 7, cornerRadius: 8))
            .keyboardShortcut(.cancelAction)
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.4)
            .foregroundStyle(theme.inkMuted)
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(theme.divider)
            .frame(height: 1)
    }
}
