import AppKit
import StarPauseCore
import SwiftUI

private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
public final class PauseOverlayController {
    private var panel: NSPanel?
    private let daemonClient: DaemonClient
    private let onUnlock: (RuleTarget, String?) -> Void
    private let onCloseTarget: (RuleTarget) -> Void

    public init(
        daemonClient: DaemonClient,
        onUnlock: @escaping (RuleTarget, String?) -> Void,
        onCloseTarget: @escaping (RuleTarget) -> Void
    ) {
        self.daemonClient = daemonClient
        self.onUnlock = onUnlock
        self.onCloseTarget = onCloseTarget
    }

    public func show(target: RuleTarget, status: BlockStatus, originalURL: String?) {
        dismiss()

        let pauseSeconds = daemonClient.state.config.pauseSeconds
        let view = PauseOverlayView(
            target: target,
            status: status,
            pauseSeconds: pauseSeconds,
            onClose: { [weak self] in
                self?.dismiss()
                self?.onCloseTarget(target)
            },
            onUnlockMinutes: { [weak self] minutes in
                guard let self else { return }
                Task { @MainActor in
                    let resp = await self.daemonClient.requestSession(target: target, durationMinutes: minutes)
                    self.dismiss()
                    if resp?.ok == true {
                        self.onUnlock(target, originalURL)
                    }
                }
            }
        )

        let hosting = NSHostingView(rootView: view)
        hosting.sizingOptions = .intrinsicContentSize

        let panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 320),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.contentView = hosting
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.panel = panel
    }

    public func dismiss() {
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }
}

private enum PauseStep {
    case shield
    case countdown(remaining: Int)
    case durationPicker
}

struct PauseOverlayView: View {
    let target: RuleTarget
    let status: BlockStatus
    let pauseSeconds: Int
    let onClose: () -> Void
    let onUnlockMinutes: (Int) -> Void

    @State private var step: PauseStep = .shield
    @State private var selectedMinutes: Int = 5
    @State private var isCustomSelected: Bool = false
    @State private var customMinutesText: String = "20"
    @State private var countdownTimer: Timer?

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 22, style: .continuous)

        VStack(spacing: 18) {
            ZStack(alignment: .bottomTrailing) {
                TargetIconView(target: target, size: 56)

                Image(systemName: iconName)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isHardBlocked ? Color.red : Color.accentColor)
                    .frame(width: 22, height: 22)
                    .background(.regularMaterial, in: Circle())
                    .overlay(
                        Circle().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                    )
                    .offset(x: 5, y: 5)
            }

            VStack(spacing: 6) {
                Text(titleText)
                    .font(.system(size: 20, weight: .bold))
                    .multilineTextAlignment(.center)

                Text(target.displayName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.85))

                Text(subtitleText)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            actionArea
        }
        .padding(28)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .background(.ultraThinMaterial, in: cardShape)
        .overlay(
            cardShape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .onDisappear {
            countdownTimer?.invalidate()
            countdownTimer = nil
        }
    }

    private var isHardBlocked: Bool {
        switch status {
        case .blockedBySchedule, .dailyLimitReached:
            return true
        default:
            return false
        }
    }

    private var iconName: String {
        switch status {
        case .blockedBySchedule:
            return "moon.fill"
        case .dailyLimitReached:
            return "hand.raised.fill"
        default:
            return "hourglass"
        }
    }

    private var titleText: String {
        switch status {
        case .blockedBySchedule, .dailyLimitReached:
            return "Blocked right now"
        default:
            return "StarPause is protecting you"
        }
    }

    private var subtitleText: String {
        switch status {
        case .blockedBySchedule(let schedule):
            return "Restriction window \(formatMinute(schedule.startMinute)) – \(formatMinute(schedule.endMinute))"
        case .dailyLimitReached(let rule, let usage):
            if rule.dailyLimit == 0 {
                return "Always blocked"
            }
            switch rule.mode {
            case .byOpens:
                return "Opened \(usage.opensUsed)/\(rule.dailyLimit) times today"
            case .byDuration:
                return "Used \(usage.minutesUsed)/\(rule.dailyLimit) min today"
            }
        case .requiresPause(let rule, let usage):
            switch rule.mode {
            case .byOpens:
                return "Opened \(usage.opensUsed)/\(rule.dailyLimit) times today"
            case .byDuration:
                return "Used \(usage.minutesUsed)/\(rule.dailyLimit) min today"
            }
        default:
            return ""
        }
    }

    @ViewBuilder
    private var actionArea: some View {
        if isHardBlocked {
            Button(action: onClose) {
                Text("Close")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        } else {
            switch step {
            case .shield:
                VStack(spacing: 10) {
                    Button(action: onClose) {
                        Text("Close")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)

                    Button(action: startCountdown) {
                        Text("Request access")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }

            case .countdown(let remaining):
                let elapsedFraction = min(1.0, max(0.0, 1.0 - Double(remaining) / Double(max(1, pauseSeconds))))
                VStack(spacing: 10) {
                    Button(action: onClose) {
                        Text("Close")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)

                    VStack(spacing: 8) {
                        Button(action: {}) {
                            Text("Available in \(remaining)s")
                                .monospacedDigit()
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .disabled(true)

                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.primary.opacity(0.10))
                                Capsule()
                                    .fill(Color.accentColor)
                                    .frame(width: max(0, geo.size.width * elapsedFraction))
                            }
                        }
                        .frame(height: 4)
                    }
                }

            case .durationPicker:
                VStack(spacing: 14) {
                    HStack(spacing: 8) {
                        durationPill(minutes: 5)
                        durationPill(minutes: 10)
                        durationPill(minutes: 15)
                        DurationPillButton(title: "Custom", isSelected: isCustomSelected) {
                            isCustomSelected = true
                        }
                    }

                    if isCustomSelected {
                        HStack(spacing: 8) {
                            Text("Minutes:")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            TextField("20", text: $customMinutesText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 72)
                        }
                    }

                    HStack(spacing: 10) {
                        Button(action: onClose) {
                            Text("Close")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)

                        Button(action: {
                            let mins = effectiveMinutes
                            guard mins > 0 else { return }
                            onUnlockMinutes(mins)
                        }) {
                            Text("Unlock \(effectiveMinutes) minutes")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(effectiveMinutes <= 0)
                    }
                }
            }
        }
    }

    private var effectiveMinutes: Int {
        if isCustomSelected {
            return max(0, Int(customMinutesText.trimmingCharacters(in: .whitespaces)) ?? 0)
        }
        return selectedMinutes
    }

    private func durationPill(minutes: Int) -> some View {
        let selected = !isCustomSelected && selectedMinutes == minutes
        return DurationPillButton(title: "\(minutes) min", isSelected: selected) {
            isCustomSelected = false
            selectedMinutes = minutes
        }
    }

    private func startCountdown() {
        if pauseSeconds <= 0 {
            step = .durationPicker
            return
        }
        step = .countdown(remaining: pauseSeconds)
        countdownTimer?.invalidate()
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { timer in
            Task { @MainActor in
                if case .countdown(let remaining) = step {
                    if remaining <= 1 {
                        timer.invalidate()
                        countdownTimer = nil
                        step = .durationPicker
                    } else {
                        step = .countdown(remaining: remaining - 1)
                    }
                }
            }
        }
    }

    private func formatMinute(_ minute: Int) -> String {
        let h = (minute / 60) % 24
        let m = minute % 60
        return String(format: "%02d:%02d", h, m)
    }
}

private struct DurationPillButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .background(
                    shape.fill(isSelected ? Color.accentColor : Color.primary.opacity(isHovered ? 0.13 : 0.08))
                )
                .overlay(
                    shape.strokeBorder(
                        isSelected ? Color.clear : Color.primary.opacity(0.12),
                        lineWidth: 0.5
                    )
                )
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
