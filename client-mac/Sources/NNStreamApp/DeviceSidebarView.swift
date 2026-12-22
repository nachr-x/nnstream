import AppKit
import NNStreamCoreBridge
import SwiftUI

struct DeviceSidebarView: View {
    @ObservedObject var session: StreamSession
    let appDelegate: AppDelegate

    @Environment(\.colorScheme) private var colorScheme

    private var theme: NNTheme { NNTheme(colorScheme: colorScheme) }
    private var l10n: L10n { session.l10n }

    var body: some View {
        VStack(spacing: 0) {
            // Native macOS traffic-light space (intentionally clean with no redundant app title/logo)
            Color.clear
                .frame(height: 40)

            // Section Header: Devices + Add
            HStack(spacing: 8) {
                Text(l10n.sidebarDevices.uppercased())
                    .font(.system(size: 11.5, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(theme.inkMuted)

                Spacer()

                Button {
                    appDelegate.clearTextFocus()
                    session.addDevice()
                    if let created = session.selectedDevice {
                        session.hostEditor.open(device: created, isNew: true)
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.inkSecondary)
                        .frame(width: 24, height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .disabled(session.isConnecting)
                .help(l10n.addDeviceTooltip)
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 10)

            // Device Cards List
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(session.devices) { device in
                        deviceRow(device)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }

            // Footer: Duplicate / Delete + Version
            Rectangle()
                .fill(theme.divider)
                .frame(height: 1)

            HStack(spacing: 6) {
                Button {
                    appDelegate.clearTextFocus()
                    session.duplicateDevice(id: session.selectedDeviceId)
                } label: {
                    Image(systemName: "square.on.square")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.inkSecondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .disabled(session.isConnecting || session.selectedDevice == nil)
                .opacity((session.isConnecting || session.selectedDevice == nil) ? 0.45 : 1.0)
                .help(l10n.duplicateDeviceTooltip)

                Button {
                    appDelegate.clearTextFocus()
                    if let selected = session.selectedDevice {
                        appDelegate.confirmDeleteDevice(selected)
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.inkSecondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .disabled(session.isConnecting || session.devices.count <= 1 || session.selectedDevice == nil)
                .opacity((session.isConnecting || session.devices.count <= 1 || session.selectedDevice == nil) ? 0.45 : 1.0)
                .help(l10n.deleteDeviceTooltip)

                Spacer()

                Button {
                    appDelegate.clearTextFocus()
                    session.hostEditor.dismiss()
                    session.globalSettings.open()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(theme.inkSecondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .disabled(session.isConnecting)
                .opacity(session.isConnecting ? 0.45 : 1.0)
                .help(l10n.globalSettingsTooltip)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(width: 240)
        .frame(maxHeight: .infinity)
        .background(
            ZStack {
                SidebarVibrancyBackground()
                theme.sidebarTint
            }
        )
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(theme.borderSubtle)
                .frame(width: 1)
        }
    }

    private func deviceRow(_ device: DeviceProfile) -> some View {
        let isSelected = (device.id == session.selectedDeviceId)
        let cardShape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                deviceStatusIndicator(for: device)
                    .frame(width: 9, height: 9, alignment: .center)

                Text(device.displayTitle(l10n: l10n))
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? theme.inkPrimary : theme.inkSecondary)
                    .lineLimit(1)

                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(subtitleAddressLine(for: device))
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? theme.inkSecondary : theme.inkMuted)
                    .lineLimit(1)

                Text(device.modeSummary(l10n: l10n))
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(theme.inkMuted)
                    .lineLimit(1)
            }
            .padding(.leading, 17)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            cardShape
                .fill(isSelected ? theme.selectedFill : Color.clear)
        )
        .overlay(
            cardShape
                .strokeBorder(isSelected ? theme.selectedBorder : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            appDelegate.clearTextFocus()
            session.selectDevice(id: device.id)
        }
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                appDelegate.clearTextFocus()
                session.connectDevice(id: device.id)
            }
        )
        .contextMenu {
            Button(l10n.deviceContextConnect) {
                appDelegate.clearTextFocus()
                session.connectDevice(id: device.id)
            }
            .disabled(session.isConnecting || device.trimmedHost.isEmpty)

            Button(l10n.deviceContextWake) {
                appDelegate.clearTextFocus()
                session.wakeDevice(id: device.id)
            }
            .disabled(session.isConnecting || device.normalizedMacAddress == nil)

            Button(l10n.deviceContextRestart, role: .destructive) {
                appDelegate.clearTextFocus()
                appDelegate.confirmPowerAction(.restart, for: device)
            }
            .disabled(
                session.isConnecting ||
                session.hasPendingPowerAction(for: device.id) ||
                session.devicePresence(for: device.id) != .online ||
                device.trimmedHost.isEmpty
            )

            Button(l10n.deviceContextShutdown, role: .destructive) {
                appDelegate.clearTextFocus()
                appDelegate.confirmPowerAction(.shutdown, for: device)
            }
            .disabled(
                session.isConnecting ||
                session.hasPendingPowerAction(for: device.id) ||
                session.devicePresence(for: device.id) != .online ||
                device.trimmedHost.isEmpty
            )

            Divider()

            Button(l10n.deviceContextDuplicate) {
                appDelegate.clearTextFocus()
                session.duplicateDevice(id: device.id)
            }
            .disabled(session.isConnecting)

            Button(l10n.deviceContextDelete, role: .destructive) {
                appDelegate.clearTextFocus()
                appDelegate.confirmDeleteDevice(device)
            }
            .disabled(session.isConnecting || session.devices.count <= 1)
        }
    }

    private func subtitleAddressLine(for device: DeviceProfile) -> String {
        if !device.trimmedHost.isEmpty {
            return device.trimmedHost
        }
        if !device.lastGpuName.isEmpty {
            return device.lastGpuName
        }
        return l10n.deviceNoAddress
    }

    @ViewBuilder
    private func deviceStatusIndicator(for device: DeviceProfile) -> some View {
        let phase = session.wakePhase(for: device.id)
        if let powerAction = session.pendingPowerAction(for: device.id) {
            ProgressView()
                .controlSize(.mini)
                .help(powerAction == .restart ? l10n.deviceStatusRestarting : l10n.deviceStatusShuttingDown)
        } else if phase.isInProgress {
            ProgressView()
                .controlSize(.mini)
                .help(l10n.deviceStatusWaking)
        } else {
            switch phase {
            case .timeoutOffline, .timeoutServiceClosed, .failed:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .help(l10n.deviceStatusWakeFailed)
            default:
                if !device.trimmedHost.isEmpty {
                    switch session.devicePresence(for: device.id) {
                    case .online:
                        Circle()
                            .fill(theme.onlineDot)
                            .frame(width: 7, height: 7)
                            .shadow(
                                color: theme.isDark ? theme.onlineDot.opacity(0.65) : .clear,
                                radius: 4,
                                x: 0,
                                y: 0
                            )
                            .help(l10n.deviceStatusOnline)
                    case .offline:
                        Circle()
                            .fill(theme.offlineDot)
                            .frame(width: 7, height: 7)
                            .help(l10n.deviceStatusOffline)
                    case .unknown:
                        Circle()
                            .fill(theme.offlineDot.opacity(0.45))
                            .frame(width: 7, height: 7)
                    }
                } else {
                    Circle()
                        .fill(theme.offlineDot.opacity(0.35))
                        .frame(width: 7, height: 7)
                }
            }
        }
    }
}
