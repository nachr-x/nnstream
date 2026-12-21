import AppKit
import Foundation
import SwiftUI

enum MacValidationState: Equatable {
    case empty
    case valid
    case invalid
}

@MainActor
final class HostEditorController: ObservableObject {
    @Published var isPresented: Bool = false
    @Published var isNewDevice: Bool = false
    @Published var draftName: String = ""
    @Published var draftHost: String = ""
    @Published var draftMac: String = ""

    func open(device: DeviceProfile, isNew: Bool = false) {
        isNewDevice = isNew
        draftName = device.name
        draftHost = device.host
        draftMac = device.macAddress
        isPresented = true
    }

    func dismiss() {
        isPresented = false
    }

    var macValidationState: MacValidationState {
        let trimmed = draftMac.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .empty
        }
        return DeviceProfile.normalizeMacAddress(trimmed) != nil ? .valid : .invalid
    }

    var canSave: Bool {
        macValidationState != .invalid
    }
}

struct HostEditorSheet: View {
    @ObservedObject var editor: HostEditorController
    @ObservedObject var session: StreamSession
    let appDelegate: AppDelegate

    @Environment(\.colorScheme) private var colorScheme

    private var theme: NNTheme { NNTheme(colorScheme: colorScheme) }
    private var l10n: L10n { session.l10n }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 16)

            formSection
                .padding(.horizontal, 20)
                .padding(.bottom, 20)

            Rectangle()
                .fill(theme.divider)
                .frame(height: 1)

            footerSection
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .background(theme.sheetFooterBg)
        }
        .frame(width: 440)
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
                    Image(systemName: "server.rack")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(theme.accentBright)
                )

            VStack(alignment: .leading, spacing: 3) {
                Text(editor.isNewDevice ? l10n.editorTitleAdd : l10n.editorTitleEdit)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.inkPrimary)

                Text(l10n.editorSubtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button {
                appDelegate.clearTextFocus()
                editor.dismiss()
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

    private var formSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Field 1: Device Name
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(l10n.labelDeviceName)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(theme.inkPrimary)
                    optionalBadge
                }

                TextField(l10n.deviceNamePlaceholder, text: $editor.draftName)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.inkPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(fieldBackground(isInvalid: false))
                    .onSubmit {
                        saveIfValid()
                    }
            }

            // Field 2: Host IP / Hostname
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n.editorHostLabel)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(theme.inkPrimary)

                HStack(spacing: 8) {
                    Image(systemName: "network")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.accentBright)

                    TextField(l10n.hostPlaceholder, text: $editor.draftHost)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.inkPrimary)
                        .onSubmit {
                            saveIfValid()
                        }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(fieldBackground(isInvalid: false))

                Text(l10n.editorPortHint)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.inkMuted)
            }

            // Field 3: MAC Address
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(l10n.labelMacAddress)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(theme.inkPrimary)
                    optionalBadge
                }

                HStack(spacing: 8) {
                    TextField("AA:BB:CC:DD:EE:FF", text: $editor.draftMac)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.inkPrimary)
                        .onSubmit {
                            saveIfValid()
                        }

                    switch editor.macValidationState {
                    case .valid:
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(theme.onlineDot)
                    case .invalid:
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(Color.orange)
                    case .empty:
                        EmptyView()
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(fieldBackground(isInvalid: editor.macValidationState == .invalid))

                Text(editor.macValidationState == .invalid ? l10n.editorMacInvalidHint : l10n.editorMacHint)
                    .font(.system(size: 11.5))
                    .foregroundStyle(editor.macValidationState == .invalid ? Color.orange : theme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footerSection: some View {
        HStack(spacing: 12) {
            Text(l10n.editorShortcutHint)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(theme.inkMuted)

            Spacer()

            Button(l10n.alertCancel) {
                appDelegate.clearTextFocus()
                editor.dismiss()
            }
            .buttonStyle(NNSecondaryButtonStyle(theme: theme, verticalPadding: 7, horizontalPadding: 14))
            .keyboardShortcut(.cancelAction)

            Button(l10n.editorSaveButton) {
                saveIfValid()
            }
            .buttonStyle(
                NNPrimaryButtonStyle(
                    theme: theme,
                    isDisabled: !editor.canSave,
                    verticalPadding: 7,
                    cornerRadius: 8
                )
            )
            .disabled(!editor.canSave)
            .keyboardShortcut(.return, modifiers: [.command])
        }
    }

    private var optionalBadge: some View {
        Text(l10n.editorOptionalBadge)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(theme.inkMuted)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Capsule()
                    .fill(theme.controlWell)
            )
            .overlay(
                Capsule()
                    .strokeBorder(theme.borderSubtle, lineWidth: 1)
            )
    }

    private func fieldBackground(isInvalid: Bool) -> some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(theme.controlWell)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isInvalid ? Color.orange.opacity(0.65) : theme.borderSubtle,
                        lineWidth: 1
                    )
            )
    }

    private func saveIfValid() {
        guard editor.canSave else { return }
        let cleanName = editor.draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHost = editor.draftHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanMacRaw = editor.draftMac.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedMac = cleanMacRaw.isEmpty
            ? ""
            : (DeviceProfile.normalizeMacAddress(cleanMacRaw) ?? cleanMacRaw)

        session.deviceName = cleanName
        session.hostAddress = cleanHost
        session.macAddress = normalizedMac
        appDelegate.clearTextFocus()
        editor.dismiss()
    }
}
