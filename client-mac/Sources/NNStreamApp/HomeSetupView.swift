import AppKit
import NNStreamCoreBridge
import SwiftUI

struct HomeSetupView: View {
    @ObservedObject var session: StreamSession
    @ObservedObject var hostEditor: HostEditorController
    @ObservedObject var gamepadManager: GamepadManager
    let appDelegate: AppDelegate

    @Environment(\.colorScheme) private var colorScheme

    private var theme: NNTheme { NNTheme(colorScheme: colorScheme) }
    private var l10n: L10n { session.l10n }
    private let rightControlWidth: CGFloat = 290

    var body: some View {
        HStack(spacing: 0) {
            DeviceSidebarView(session: session, appDelegate: appDelegate)

            VStack(spacing: 0) {
                topUtilityBar
                    .padding(.horizontal, 24)
                    .frame(height: 40)

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 14) {
                        heroDeviceCard
                        videoNetworkCard
                        bottomSettingsGrid
                    }
                    .frame(maxWidth: 760)
                    .padding(.horizontal, 24)
                    .padding(.top, 6)
                    .padding(.bottom, 22)
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.canvas)
        }
        .ignoresSafeArea(.container, edges: .top)
        .sheet(isPresented: $hostEditor.isPresented) {
            HostEditorSheet(editor: hostEditor, session: session, appDelegate: appDelegate)
        }
        .onAppear {
            DispatchQueue.main.async {
                appDelegate.clearTextFocus()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                if !session.isConnected {
                    appDelegate.clearTextFocus()
                }
            }
        }
    }

    // MARK: - Top Utility Bar

    private var topUtilityBar: some View {
        HStack(spacing: 12) {
            Spacer()

            if session.hasNonIdleStatusMessage {
                dynamicStatusPill
            }

            Menu {
                ForEach(AppLanguage.allCases) { lang in
                    Button {
                        session.appLanguage = lang
                    } label: {
                        if session.appLanguage == lang {
                            Label(lang.menuTitle(isChinese: l10n.isChinese), systemImage: "checkmark")
                        } else {
                            Text(lang.menuTitle(isChinese: l10n.isChinese))
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "globe")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.inkSecondary)
                    Text(session.appLanguage.shortTitle(isChinese: l10n.isChinese))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.inkPrimary)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(theme.inkMuted)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(theme.secondaryButtonBg))
                .overlay(Capsule().strokeBorder(theme.secondaryButtonBorder, lineWidth: 1))
                .shadow(
                    color: theme.isDark ? .clear : Color(hex: 0x0F172A, opacity: 0.04),
                    radius: 1.5,
                    x: 0,
                    y: 1
                )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .focusEffectDisabled()
            .help(l10n.languageTooltip)
        }
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var dynamicStatusPill: some View {
        let isBusy = session.isConnecting || !session.pendingPowerActionByDevice.isEmpty
        let lower = session.statusMessage.lowercased()
        let isError = !isBusy && (
            lower.contains("fail") ||
            lower.contains("error") ||
            lower.contains("timed out") ||
            lower.contains("失败") ||
            lower.contains("超时") ||
            lower.contains("错误") ||
            lower.contains("无效") ||
            lower.contains("请输入") ||
            lower.contains("enter your")
        )

        HStack(spacing: 6) {
            if isBusy {
                ProgressView()
                    .controlSize(.mini)
            } else if isError {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.orange)
            } else {
                Circle()
                    .fill(theme.inkMuted)
                    .frame(width: 6, height: 6)
            }

            Text(session.statusMessage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isError ? Color.orange : theme.inkSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(isError ? Color.orange.opacity(theme.isDark ? 0.14 : 0.10) : theme.controlWell)
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    isError ? Color.orange.opacity(0.32) : theme.borderSubtle,
                    lineWidth: 1
                )
        )
        .frame(maxWidth: 440, alignment: .trailing)
    }

    // MARK: - Section 1: Hero Device Card

    private var heroDeviceCard: some View {
        let selected = session.selectedDevice
        let gpuName = selected?.lastGpuName ?? ""
        let trimmedHost = session.hostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleText = selected?.displayTitle(l10n: l10n) ?? l10n.deviceUntitled
        let canConnect = !session.isConnecting && !trimmedHost.isEmpty
        let canWake = !session.isConnecting && DeviceProfile.normalizeMacAddress(session.macAddress) != nil
        let isOnline = session.devicePresence(for: session.selectedDeviceId) == .online
        let canPower = !session.isConnecting
            && !session.hasPendingPowerAction(for: session.selectedDeviceId)
            && isOnline
            && !trimmedHost.isEmpty

        return NNCard(
            theme: theme,
            isHero: true,
            padding: EdgeInsets(top: 18, leading: 20, bottom: 18, trailing: 20)
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 20) {
                    // Left: Status + GPU pills, Title + Edit Pill (No IP / MAC lines)
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            heroStatusBadge(trimmedHost: trimmedHost, isOnline: isOnline)

                            if !gpuName.isEmpty {
                                HStack(spacing: 5) {
                                    Image(systemName: "cpu")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(theme.inkSecondary)
                                    Text(gpuName)
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .foregroundStyle(theme.inkSecondary)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3.5)
                                .background(Capsule().fill(theme.controlWell))
                                .overlay(Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1))
                            }
                        }

                        HStack(spacing: 10) {
                            Text(titleText)
                                .font(.system(size: 22, weight: .bold))
                                .tracking(-0.3)
                                .foregroundStyle(theme.inkPrimary)
                                .lineLimit(1)

                            Button {
                                appDelegate.clearTextFocus()
                                if let device = selected {
                                    hostEditor.open(device: device, isNew: false)
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "pencil")
                                        .font(.system(size: 10.5, weight: .semibold))
                                    Text(l10n.heroEditButton)
                                        .font(.system(size: 11.5, weight: .medium))
                                }
                                .foregroundStyle(theme.inkSecondary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3.5)
                                .background(Capsule().fill(theme.secondaryButtonBg))
                                .overlay(Capsule().strokeBorder(theme.secondaryButtonBorder, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .focusEffectDisabled()
                            .disabled(session.isConnecting || selected == nil)
                        }

                        if trimmedHost.isEmpty {
                            Text(l10n.heroBlankHostHint)
                                .font(.system(size: 12))
                                .foregroundStyle(theme.inkMuted)
                        }
                    }

                    Spacer(minLength: 8)

                    // Right: Primary CTA + WOL / Power
                    VStack(spacing: 8) {
                        Button {
                            appDelegate.clearTextFocus()
                            DispatchQueue.main.async {
                                session.connect()
                            }
                        } label: {
                            HStack(spacing: 7) {
                                if session.isConnecting {
                                    ProgressView()
                                        .controlSize(.small)
                                        .colorScheme(.dark)
                                } else {
                                    Image(systemName: "bolt.fill")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                                Text(session.isConnecting ? l10n.connectingButton : l10n.heroConnectButton)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(NNPrimaryButtonStyle(theme: theme, isDisabled: !canConnect))
                        .disabled(!canConnect)

                        HStack(spacing: 8) {
                            if session.isWakingSelectedDevice {
                                Button {
                                    appDelegate.clearTextFocus()
                                    session.stopWakeMonitoring(for: session.selectedDeviceId, clearStatus: true)
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "stop.fill")
                                            .font(.system(size: 10.5))
                                        Text(l10n.wolStopButton)
                                    }
                                    .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(NNSecondaryButtonStyle(theme: theme))
                                .focusEffectDisabled()
                            } else {
                                Button {
                                    appDelegate.clearTextFocus()
                                    session.wakeDevice(id: session.selectedDeviceId)
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "network")
                                            .font(.system(size: 11))
                                            .foregroundStyle(theme.inkSecondary)
                                        Text(l10n.heroWakeButton)
                                    }
                                    .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(NNSecondaryButtonStyle(theme: theme, isDisabled: !canWake))
                                .focusEffectDisabled()
                                .disabled(!canWake)
                            }

                            Menu {
                                Button(role: .destructive) {
                                    if let device = selected {
                                        appDelegate.clearTextFocus()
                                        appDelegate.confirmPowerAction(.restart, for: device)
                                    }
                                } label: {
                                    Label(l10n.deviceContextRestart, systemImage: "arrow.clockwise")
                                }
                                .disabled(!canPower)

                                Button(role: .destructive) {
                                    if let device = selected {
                                        appDelegate.clearTextFocus()
                                        appDelegate.confirmPowerAction(.shutdown, for: device)
                                    }
                                } label: {
                                    Label(l10n.deviceContextShutdown, systemImage: "power")
                                }
                                .disabled(!canPower)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "power")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(theme.inkSecondary)
                                    Text(l10n.heroPowerButton)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(canPower ? theme.inkPrimary : theme.inkMuted.opacity(0.6))
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(theme.inkMuted)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(theme.secondaryButtonBg)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(theme.secondaryButtonBorder, lineWidth: 1)
                                )
                                .shadow(
                                    color: theme.isDark ? .clear : Color(hex: 0x0F172A, opacity: 0.04),
                                    radius: 1.5,
                                    x: 0,
                                    y: 1
                                )
                                .opacity(canPower ? 1.0 : 0.55)
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .focusEffectDisabled()
                            .disabled(!canPower)
                        }
                    }
                    .frame(width: 212)
                }

                if session.visibleWakePhaseForSelectedDevice != .idle {
                    wakeStatusBanner(phase: session.visibleWakePhaseForSelectedDevice)
                }
            }
        }
    }

    @ViewBuilder
    private func heroStatusBadge(trimmedHost: String, isOnline: Bool) -> some View {
        let phase = session.wakePhase(for: session.selectedDeviceId)
        if let powerAction = session.pendingPowerAction(for: session.selectedDeviceId) {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(powerAction == .restart ? l10n.deviceStatusRestarting : l10n.deviceStatusShuttingDown)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.inkSecondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 3.5)
            .background(Capsule().fill(theme.controlWell))
            .overlay(Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1))
        } else if phase.isInProgress {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(l10n.deviceStatusWaking)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.inkSecondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 3.5)
            .background(Capsule().fill(theme.controlWell))
            .overlay(Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1))
        } else if isOnline && !trimmedHost.isEmpty {
            HStack(spacing: 6) {
                Circle()
                    .fill(theme.onlineDot)
                    .frame(width: 6, height: 6)
                Text(l10n.heroOnlineReady)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.onlinePillText)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 3.5)
            .background(Capsule().fill(theme.onlinePillBg))
            .overlay(Capsule().strokeBorder(theme.onlinePillBorder, lineWidth: 1))
        } else {
            HStack(spacing: 6) {
                Circle()
                    .fill(theme.offlineDot)
                    .frame(width: 6, height: 6)
                Text(trimmedHost.isEmpty ? l10n.deviceNoAddress : l10n.heroOffline)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.inkSecondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 3.5)
            .background(Capsule().fill(theme.controlWell))
            .overlay(Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1))
        }
    }

    @ViewBuilder
    private func wakeStatusBanner(phase: WakePhase) -> some View {
        let message: String = {
            switch phase {
            case .idle:
                return ""
            case .sending:
                return l10n.wolSending
            case .waitingForHost(let sec):
                return l10n.wolWaiting(sec)
            case .hostNetworkAlive(let sec):
                return l10n.wolHostNetworkAlive(sec)
            case .online(let sec):
                return l10n.wolOnline(sec)
            case .sentNoHost:
                return l10n.wolSentNoHost
            case .timeoutOffline(let totalSec):
                return l10n.wolTimeoutOffline(totalSec)
            case .timeoutServiceClosed(let totalSec):
                return l10n.wolTimeoutServiceClosed(totalSec)
            case .failed(let msg):
                return msg
            }
        }()

        if phase != .idle {
            HStack(spacing: 8) {
                switch phase {
                case .sending, .waitingForHost, .hostNetworkAlive:
                    ProgressView()
                        .controlSize(.small)
                case .online:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.onlineDot)
                case .sentNoHost:
                    Image(systemName: "paperplane.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.accentBright)
                case .timeoutOffline, .timeoutServiceClosed, .failed:
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.orange)
                case .idle:
                    EmptyView()
                }

                Text(message)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(theme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 6)

                if !phase.isInProgress {
                    Button {
                        appDelegate.clearTextFocus()
                        session.stopWakeMonitoring(for: session.selectedDeviceId, clearStatus: true)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(theme.inkMuted)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help(l10n.wolDismissTooltip)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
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

    // MARK: - Section 2: Video & Network Settings Card

    private var videoNetworkCard: some View {
        NNCard(
            theme: theme,
            padding: EdgeInsets(top: 15, leading: 20, bottom: 13, trailing: 20)
        ) {
            VStack(alignment: .leading, spacing: 10) {
                // Header (No decorative "HEVC · Apple Silicon Metal" badge)
                HStack(spacing: 8) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.accentBright)
                    Text(l10n.cardVideoNetwork)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.inkPrimary)
                }

                VStack(spacing: 0) {
                    // Row 1: Resolution
                    settingRow(icon: "aspectratio", label: l10n.labelResolution) {
                        Menu {
                            ForEach(ResolutionPreset.allCases) { preset in
                                let label = preset.displayName(
                                    l10n: l10n,
                                    matchedWidth: session.matchedDisplayWidth,
                                    matchedHeight: session.matchedDisplayHeight
                                )
                                Button {
                                    session.resolutionPreset = preset
                                } label: {
                                    if session.resolutionPreset == preset {
                                        Label(label, systemImage: "checkmark")
                                    } else {
                                        Text(label)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Text(session.resolutionPreset.displayName(
                                    l10n: l10n,
                                    matchedWidth: session.matchedDisplayWidth,
                                    matchedHeight: session.matchedDisplayHeight
                                ))
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .foregroundStyle(theme.inkPrimary)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(theme.inkMuted)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .frame(width: rightControlWidth)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(theme.controlWell)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(theme.borderSubtle, lineWidth: 1)
                            )
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .focusEffectDisabled()
                    }

                    // Conditional Row: Custom Width x Height
                    if session.resolutionPreset == .custom {
                        hairlineDivider
                        settingRow(icon: "arrow.up.left.and.arrow.down.right", label: l10n.labelCustomSize) {
                            HStack(spacing: 8) {
                                TextField(l10n.placeholderWidth, value: $session.customWidth, format: .number)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .foregroundStyle(theme.inkPrimary)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5.5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(theme.controlWell)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(theme.borderSubtle, lineWidth: 1)
                                    )

                                Text("×")
                                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                                    .foregroundStyle(theme.inkMuted)

                                TextField(l10n.placeholderHeight, value: $session.customHeight, format: .number)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .foregroundStyle(theme.inkPrimary)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5.5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(theme.controlWell)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(theme.borderSubtle, lineWidth: 1)
                                    )
                            }
                            .frame(width: rightControlWidth)
                        }
                    }

                    hairlineDivider

                    // Row 2: Target Frame Rate
                    settingRow(icon: "speedometer", label: l10n.labelTargetFps) {
                        NNSegmentedControl(
                            theme: theme,
                            options: [
                                NNSegmentedOption(value: 30, label: "30Hz"),
                                NNSegmentedOption(value: 60, label: "60Hz"),
                                NNSegmentedOption(value: 90, label: "90Hz"),
                                NNSegmentedOption(value: 120, label: "120Hz"),
                                NNSegmentedOption(value: 144, label: "144Hz"),
                            ],
                            selection: $session.targetFps,
                            equalWidth: true
                        )
                        .frame(width: rightControlWidth)
                    }

                    hairlineDivider

                    // Row 3: Target Bitrate
                    bitrateSettingRow

                    hairlineDivider

                    // Row 4: FEC Redundancy (No "(推荐 10%)" visible text; kept in tooltip)
                    settingRow(icon: "shield.lefthalf.filled", label: l10n.labelFecShort, tooltip: l10n.fecTooltip) {
                        NNSegmentedControl(
                            theme: theme,
                            options: [
                                NNSegmentedOption(value: 0, label: l10n.fecSegOff),
                                NNSegmentedOption(value: 10, label: "10%"),
                                NNSegmentedOption(value: 15, label: "15%"),
                                NNSegmentedOption(value: 20, label: "20%"),
                            ],
                            selection: $session.fecPercent,
                            equalWidth: true
                        )
                        .frame(width: rightControlWidth)
                    }

                    hairlineDivider

                    // Row 5: Brightness Scale
                    settingRow(
                        icon: "sun.max",
                        label: l10n.labelBrightness,
                        tooltip: l10n.brightnessTooltip,
                        verticalPadding: 8
                    ) {
                        HStack(spacing: 12) {
                            Slider(value: $session.brightnessScale, in: 0.7...1.5, step: 0.05)
                                .tint(theme.accent)
                                .controlSize(.small)
                                .onChange(of: session.brightnessScale) { _, newVal in
                                    session.metalView.updateColorCalibration(
                                        sdrWhiteNits: Float(session.hostSdrWhiteNits),
                                        brightnessScale: Float(newVal)
                                    )
                                }

                            monospaceBadge(String(format: "%.2fx", session.brightnessScale))
                        }
                        .frame(width: rightControlWidth)
                    }
                }
            }
        }
    }

    private var bitrateSettingRow: some View {
        let recMbps = Int(session.recommendedBitrateMbps)
        let showRecPill = !session.isBitrateAuto && Int(session.bitrateMbps) != recMbps

        return HStack(spacing: 12) {
            HStack(spacing: 9) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(theme.inkSecondary)
                    .frame(width: 18)

                Text(l10n.labelTargetBitrate)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.inkPrimary)

                if session.isBitrateAuto {
                    Text(l10n.bitrateAutoBadge)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(theme.inkMuted)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(theme.controlWell))
                        .overlay(Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1))
                } else if showRecPill {
                    Button {
                        appDelegate.clearTextFocus()
                        session.enableAutoBitrate()
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(l10n.bitrateRecommendedPill(recMbps))
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                        }
                        .foregroundStyle(theme.accentBright)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(
                            Capsule()
                                .fill(theme.accent.opacity(theme.isDark ? 0.16 : 0.10))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(theme.accentBright.opacity(0.32), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                } else {
                    Button {
                        appDelegate.clearTextFocus()
                        session.enableAutoBitrate()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 9, weight: .semibold))
                            Text(l10n.bitrateRestoreAutoPill)
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(theme.inkSecondary)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(theme.controlWell))
                        .overlay(Capsule().strokeBorder(theme.borderSubtle, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }
            }

            Spacer(minLength: 12)

            HStack(spacing: 12) {
                Slider(
                    value: Binding(
                        get: { session.bitrateMbps },
                        set: { session.setUserBitrateMbps($0) }
                    ),
                    in: 20...300,
                    step: 10
                )
                .tint(theme.accent)
                .controlSize(.small)

                monospaceBadge("\(Int(session.bitrateMbps)) Mbps")
            }
            .frame(width: rightControlWidth)
        }
        .padding(.vertical, 9)
    }

    private func settingRow<Control: View>(
        icon: String,
        label: String,
        tooltip: String? = nil,
        verticalPadding: CGFloat = 9,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(theme.inkSecondary)
                    .frame(width: 18)

                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.inkPrimary)
            }
            .help(tooltip ?? "")

            Spacer(minLength: 12)

            control()
        }
        .padding(.vertical, verticalPadding)
    }

    private func monospaceBadge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(theme.inkPrimary)
            .frame(width: 82)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(theme.controlWell)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(theme.borderSubtle, lineWidth: 1)
            )
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(theme.divider)
            .frame(height: 1)
    }

    // MARK: - Section 3: Bottom 2-Column Equal-Height Cards

    private var bottomSettingsGrid: some View {
        HStack(alignment: .top, spacing: 14) {
            displayAudioCard
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            PeripheralsCardView(session: session, gamepadManager: gamepadManager)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var displayAudioCard: some View {
        NNCard(
            theme: theme,
            padding: EdgeInsets(top: 15, leading: 18, bottom: 14, trailing: 18)
        ) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "display")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(theme.accentBright)
                    Text(l10n.cardDisplayAudio)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.inkPrimary)
                }
                .padding(.bottom, 2)

                VStack(alignment: .leading, spacing: 0) {
                    NNSwitchRow(
                        theme: theme,
                        icon: "sparkles.tv",
                        title: l10n.switchHdrTitle,
                        subtitle: l10n.switchHdrSubtitle,
                        isOn: $session.hdrEnabled
                    )
                    .padding(.vertical, 9)

                    hairlineDivider

                    VStack(alignment: .leading, spacing: 10) {
                        NNSwitchRow(
                            theme: theme,
                            icon: "rectangle.on.rectangle",
                            title: l10n.switchVddTitle,
                            subtitle: l10n.switchVddSubtitle,
                            isOn: $session.useVirtualDisplay
                        )

                        // Nested child switch indented with left hairline guide
                        HStack(spacing: 0) {
                            Rectangle()
                                .fill(theme.childIndentLine)
                                .frame(width: 1.5)
                                .padding(.leading, 8)
                                .padding(.trailing, 11)

                            NNSwitchRow(
                                theme: theme,
                                icon: "clock",
                                title: l10n.switchKeepVddTitle,
                                subtitle: l10n.switchKeepVddSubtitle,
                                isOn: $session.keepVirtualDisplayOnDisconnect,
                                isIndentedChild: true,
                                isDisabled: !session.useVirtualDisplay
                            )
                        }
                    }
                    .padding(.vertical, 9)

                    hairlineDivider

                    NNSwitchRow(
                        theme: theme,
                        icon: "speaker.slash",
                        title: l10n.switchMuteHostTitle,
                        subtitle: l10n.switchMuteHostSubtitle,
                        isOn: $session.muteHostAudio
                    )
                    .padding(.top, 9)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

private struct PeripheralsCardView: View {
    @ObservedObject var session: StreamSession
    @ObservedObject var gamepadManager: GamepadManager

    @Environment(\.colorScheme) private var colorScheme

    private var theme: NNTheme { NNTheme(colorScheme: colorScheme) }
    private var l10n: L10n { session.l10n }

    var body: some View {
        NNCard(
            theme: theme,
            padding: EdgeInsets(top: 15, leading: 18, bottom: 14, trailing: 18)
        ) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "gamecontroller")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(theme.accentBright)
                    Text(l10n.cardPeripherals)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.inkPrimary)
                }
                .padding(.bottom, 2)

                VStack(alignment: .leading, spacing: 0) {
                    NNSwitchRow(
                        theme: theme,
                        icon: "gamecontroller.fill",
                        title: l10n.switchGamepadTitle,
                        subtitle: l10n.switchGamepadSubtitle,
                        isOn: $session.gamepadEnabled
                    ) {
                        if !gamepadManager.connectedControllerNames.isEmpty {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(theme.onlineDot)
                                    .frame(width: 6, height: 6)
                                Text(gamepadManager.connectedControllerNames.joined(separator: ", "))
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(theme.onlinePillText)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(theme.onlinePillBg))
                            .overlay(Capsule().strokeBorder(theme.onlinePillBorder, lineWidth: 1))
                            .padding(.top, 4)
                        }
                    }
                    .padding(.vertical, 9)

                    Rectangle()
                        .fill(theme.divider)
                        .frame(height: 1)

                    NNSwitchRow(
                        theme: theme,
                        icon: "computermouse",
                        title: l10n.switchAutoMouseTitle,
                        subtitle: l10n.switchAutoMouseSubtitle,
                        isOn: $session.autoRelativeMouseEnabled
                    )
                    .padding(.vertical, 9)

                    Rectangle()
                        .fill(theme.divider)
                        .frame(height: 1)

                    NNSwitchRow(
                        theme: theme,
                        icon: "command",
                        title: l10n.switchSwapCmdCtrlTitle,
                        subtitle: l10n.switchSwapCmdCtrlSubtitle,
                        isOn: $session.swapCommandToCtrl
                    )
                    .padding(.top, 9)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
