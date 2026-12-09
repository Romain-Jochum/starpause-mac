import AppKit
import StarPauseCore
import SwiftUI

struct InstalledAppInfo: Identifiable, Hashable {
    let bundleIdentifier: String
    let displayName: String
    let url: URL
    var id: String { bundleIdentifier }

    static func scanInstalledApps() -> [InstalledAppInfo] {
        let fm = FileManager.default
        let roots = [
            "/Applications",
            "/Applications/Utilities",
            "/System/Applications",
            "/System/Applications/Utilities",
            NSHomeDirectory() + "/Applications",
        ]
        var seen = Set<String>()
        var results: [InstalledAppInfo] = []

        for root in roots {
            let rootURL = URL(fileURLWithPath: root)
            guard let items = try? fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil) else {
                continue
            }
            for item in items where item.pathExtension == "app" {
                guard let bundle = Bundle(url: item),
                      let bundleId = bundle.bundleIdentifier,
                      bundleId != "com.starpause.app",
                      !seen.contains(bundleId) else { continue }
                seen.insert(bundleId)
                let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? item.deletingPathExtension().lastPathComponent
                results.append(InstalledAppInfo(bundleIdentifier: bundleId, displayName: name, url: item))
            }
        }
        return results.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }
}

struct MainWindowView: View {
    @ObservedObject var daemonClient: DaemonClient
    @ObservedObject var safariMonitor: SafariMonitor
    @ObservedObject var appMonitor: AppMonitor

    @State private var selectedTab: Int = 0
    @State private var editingLimit: LimitRule?
    @State private var showingAddLimit: Bool = false
    @State private var editingSchedule: ScheduleRule?
    @State private var showingAddSchedule: Bool = false
    @State private var showingSettings: Bool = false
    @State private var feedbackMessage: String?

    private let engine = RuleEngine()

    var body: some View {
        VStack(spacing: 0) {
            topHeaderBar

            banners

            Group {
                if selectedTab == 0 {
                    limitsTab
                } else {
                    schedulesTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 500, minHeight: 540)
        .background(.ultraThinMaterial, ignoresSafeAreaEdges: .all)
        .sheet(isPresented: $showingAddLimit) {
            LimitEditorSheet(existing: nil, onSave: saveLimit, onDelete: nil)
        }
        .sheet(item: $editingLimit) { rule in
            LimitEditorSheet(existing: rule, onSave: saveLimit, onDelete: { deleteLimit(rule) })
        }
        .sheet(isPresented: $showingAddSchedule) {
            ScheduleEditorSheet(
                existing: nil,
                availableTargets: allKnownTargets,
                onSave: saveSchedule,
                onDelete: nil
            )
        }
        .sheet(item: $editingSchedule) { schedule in
            ScheduleEditorSheet(
                existing: schedule,
                availableTargets: allKnownTargets,
                onSave: saveSchedule,
                onDelete: { deleteSchedule(schedule) }
            )
        }
        .sheet(isPresented: $showingSettings) {
            SettingsSheet(config: daemonClient.state.config) { updated in
                applyConfig(updated)
            }
        }
        .onAppear {
            appMonitor.refreshAccessibilityPermission()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appMonitor.refreshAccessibilityPermission()
        }
    }

    private var topHeaderBar: some View {
        let containerShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return ZStack {
            HStack(spacing: 2) {
                tabSegmentButton(title: "Limits", systemImage: "hourglass", index: 0)
                tabSegmentButton(title: "Schedules", systemImage: "moon.fill", index: 1)
            }
            .padding(2)
            .background(containerShape.fill(Color.primary.opacity(0.08)))
            .overlay(
                containerShape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
            )
            .frame(maxWidth: 230)
            .padding(.horizontal, 80)

            HStack {
                Spacer()
                Button(action: { showingSettings = true }) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Settings")
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 10)
        .padding(.horizontal, 16)
    }

    private func tabSegmentButton(title: String, systemImage: String, index: Int) -> some View {
        let isSelected = selectedTab == index
        let pillShape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return Button {
            selectedTab = index
        } label: {
            Label(title, systemImage: systemImage)
                .font(.system(size: 12.5, weight: .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .padding(.horizontal, 8)
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .background(
                    pillShape.fill(isSelected ? Color.accentColor : Color.clear)
                )
                .contentShape(pillShape)
        }
        .buttonStyle(.plain)
    }

    private var needsAccessibilityPermission: Bool {
        guard !appMonitor.accessibilityPermissionGranted else { return false }
        let config = daemonClient.state.config
        if config.limits.contains(where: { $0.isEnabled && $0.target.kind == .app }) {
            return true
        }
        return config.schedules.contains(where: { $0.isEnabled && $0.targets.contains(where: { $0.kind == .app }) })
    }

    @ViewBuilder
    private var banners: some View {
        let hasAnyBanner = safariMonitor.automationPermissionDenied
            || needsAccessibilityPermission
            || !daemonClient.isConnected
            || daemonClient.state.pendingConfigChange != nil
            || feedbackMessage != nil

        if hasAnyBanner {
            VStack(spacing: 8) {
                if safariMonitor.automationPermissionDenied {
                    BannerCardView(tint: .orange) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("Safari Automation denied (-1743). Enable StarPause in System Settings → Privacy & Security → Automation → Safari.")
                            .font(.caption)
                        Spacer()
                    }
                }

                if needsAccessibilityPermission {
                    BannerCardView(tint: .orange) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("Accessibility permission is needed to exit full-screen and minimize blocked apps.")
                            .font(.caption)
                        Spacer()
                        Button("Grant Access") {
                            appMonitor.requestAccessibilityPermission()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if !daemonClient.isConnected {
                    BannerCardView(tint: .red) {
                        Image(systemName: "bolt.slash.fill")
                            .foregroundStyle(.red)
                        Text("Daemon disconnected (/var/run/starpause.sock). Run sudo ./scripts/install.sh.")
                            .font(.caption)
                        Spacer()
                        Button("Retry") { daemonClient.refreshStatus() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }

                if let pending = daemonClient.state.pendingConfigChange {
                    PendingConfigBannerView(
                        pending: pending,
                        onConfirm: {
                            Task {
                                _ = await daemonClient.confirmPendingConfig()
                                feedbackMessage = nil
                            }
                        },
                        onCancel: {
                            Task {
                                _ = await daemonClient.cancelPendingConfig()
                                feedbackMessage = nil
                            }
                        }
                    )
                }

                if let msg = feedbackMessage {
                    BannerCardView(tint: .secondary) {
                        Text(msg)
                            .font(.caption)
                        Spacer()
                        Button("Dismiss") { feedbackMessage = nil }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
        }
    }

    private var limitsTab: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 152, maximum: 200), spacing: 14)], spacing: 14) {
                ForEach(daemonClient.state.config.limits) { rule in
                    let usage = daemonClient.state.dailyUsage[rule.target.identifier] ?? DailyUsage()
                    LimitCardView(rule: rule, usage: usage) {
                        editingLimit = rule
                    }
                }

                AddLimitTile {
                    showingAddLimit = true
                }
            }
            .padding(18)
        }
    }

    private var schedulesTab: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            ScrollView {
                VStack(spacing: 14) {
                    ForEach(daemonClient.state.config.schedules) { schedule in
                        let active = engine.isScheduleActive(schedule, at: context.date)
                        ScheduleCardView(
                            schedule: schedule,
                            isActive: active,
                            timeRangeText: "\(formatMinute(schedule.startMinute)) – \(formatMinute(schedule.endMinute))"
                        ) {
                            editingSchedule = schedule
                        }
                    }

                    AddScheduleTile {
                        showingAddSchedule = true
                    }
                }
                .padding(18)
            }
        }
    }

    private var allKnownTargets: [RuleTarget] {
        var seen = Set<RuleTarget>()
        var list: [RuleTarget] = []
        for l in daemonClient.state.config.limits {
            if seen.insert(l.target).inserted { list.append(l.target) }
        }
        for s in daemonClient.state.config.schedules {
            for t in s.targets where seen.insert(t).inserted { list.append(t) }
        }
        return list
    }

    private func saveLimit(_ rule: LimitRule) {
        var config = daemonClient.state.config
        if let idx = config.limits.firstIndex(where: { $0.id == rule.id }) {
            config.limits[idx] = rule
        } else {
            config.limits.append(rule)
        }
        applyConfig(config)
    }

    private func deleteLimit(_ rule: LimitRule) {
        var config = daemonClient.state.config
        config.limits.removeAll { $0.id == rule.id }
        applyConfig(config)
    }

    private func saveSchedule(_ schedule: ScheduleRule) {
        var config = daemonClient.state.config
        if let idx = config.schedules.firstIndex(where: { $0.id == schedule.id }) {
            config.schedules[idx] = schedule
        } else {
            config.schedules.append(schedule)
        }
        applyConfig(config)
    }

    private func deleteSchedule(_ schedule: ScheduleRule) {
        var config = daemonClient.state.config
        config.schedules.removeAll { $0.id == schedule.id }
        applyConfig(config)
    }

    private func applyConfig(_ config: RuleConfig) {
        Task {
            guard let resp = await daemonClient.updateConfig(config) else { return }
            if let status = resp.configChangeStatus {
                switch status {
                case .appliedImmediately, .queuedWithCooldown:
                    feedbackMessage = nil
                case .rejectedDuringSchedule:
                    feedbackMessage = "Weakening changes are rejected while a schedule is active."
                }
            }
        }
    }

    private func formatMinute(_ minute: Int) -> String {
        String(format: "%02d:%02d", (minute / 60) % 24, minute % 60)
    }
}

// MARK: - Banners

private struct BannerCardView<Content: View>: View {
    let tint: Color
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        HStack(spacing: 8) {
            content()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            shape.fill(Color(nsColor: .controlBackgroundColor).opacity(0.72))
        )
        .background(shape.fill(tint.opacity(0.12)))
        .overlay(
            shape.strokeBorder(tint.opacity(0.35), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
    }
}

private struct PendingConfigBannerView: View {
    let pending: PendingConfigChange
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = max(0, Int(ceil(pending.appliesAt.timeIntervalSince(context.date))))
            let nextStep = min(pending.confirmationsDone + 1, pending.requiredConfirmations)
            let stepSuffix = pending.requiredConfirmations > 1 ? " (\(nextStep)/\(pending.requiredConfirmations))" : ""
            BannerCardView(tint: .blue) {
                Image(systemName: remaining > 0 ? "clock.badge.exclamationmark" : "checkmark.circle.fill")
                    .foregroundStyle(.blue)
                if remaining > 0 {
                    Text("Weakening change\(stepSuffix) — available to confirm in \(remaining)s")
                        .font(.caption)
                        .monospacedDigit()
                } else {
                    Text("Weakening change\(stepSuffix) ready — click Confirm to apply")
                        .font(.caption.weight(.medium))
                }
                Spacer()
                if remaining > 0 {
                    Button("Confirm\(stepSuffix) (\(remaining)s)") {}
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .monospacedDigit()
                        .disabled(true)
                } else {
                    Button("Confirm\(stepSuffix)", action: onConfirm)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                Button("Cancel", action: onCancel)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }
}

// MARK: - Cards & Add Tiles

private struct LimitCardView: View {
    let rule: LimitRule
    let usage: DailyUsage
    let onTap: () -> Void

    @State private var isHovered = false

    private var usageText: String {
        if rule.dailyLimit == 0 {
            return "Always blocked"
        }
        switch rule.mode {
        case .byOpens:
            return "\(usage.opensUsed) / \(rule.dailyLimit) opens"
        case .byDuration:
            return "\(usage.minutesUsed) / \(rule.dailyLimit) min"
        }
    }

    private var usageFraction: Double {
        guard rule.dailyLimit > 0 else { return 0 }
        let used: Int
        switch rule.mode {
        case .byOpens: used = usage.opensUsed
        case .byDuration: used = usage.minutesUsed
        }
        return min(1.0, max(0.0, Double(used) / Double(rule.dailyLimit)))
    }

    private var usageTextColor: Color {
        if rule.dailyLimit == 0 || usageFraction >= 1.0 {
            return .red
        } else if usageFraction >= 0.8 {
            return .orange
        }
        return .secondary
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        Button(action: onTap) {
            VStack(spacing: 8) {
                TargetIconView(target: rule.target, size: 38)

                Text(rule.target.displayName)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(usageText)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(usageTextColor)
                    .lineLimit(1)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 118)
            .background(
                shape.fill(Color(nsColor: .controlBackgroundColor).opacity(0.72))
            )
            .overlay(
                shape.fill(isHovered ? Color.primary.opacity(0.05) : .clear)
            )
            .overlay(
                shape.strokeBorder(
                    Color.primary.opacity(isHovered ? 0.24 : 0.14),
                    lineWidth: 1
                )
            )
            .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct AddLimitTile: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: "plus")
                    .font(.system(size: 20, weight: .medium))
                Text("Add Limit")
                    .font(.system(size: 12.5, weight: .medium))
            }
            .foregroundStyle(isHovered ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 118)
            .background(
                Group {
                    if isHovered {
                        shape.fill(.ultraThinMaterial)
                    } else {
                        shape.fill(Color.clear)
                    }
                }
            )
            .overlay(
                shape.strokeBorder(
                    Color.primary.opacity(isHovered ? 0.30 : 0.16),
                    style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct ScheduleCardView: View {
    let schedule: ScheduleRule
    let isActive: Bool
    let timeRangeText: String
    let onTap: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        Button(action: onTap) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(schedule.name.isEmpty ? "Schedule" : schedule.name)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)

                        if schedule.isOvernight {
                            Text("Overnight")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.indigo)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.indigo.opacity(0.16)))
                                .overlay(
                                    Capsule().strokeBorder(Color.indigo.opacity(0.30), lineWidth: 0.5)
                                )
                        }
                    }

                    Text(timeRangeText)
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)

                    HStack(spacing: 6) {
                        ForEach(schedule.targets.prefix(5), id: \.self) { target in
                            TargetIconView(target: target, size: 16)
                        }
                        Text(schedule.targets.map(\.displayName).joined(separator: ", "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                Image(systemName: isActive ? "lock.fill" : "lock.open")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isActive ? Color.red : Color.secondary)
                    .frame(width: 28, height: 28)
                    .background(
                        Group {
                            if isActive {
                                Circle().fill(Color.red.opacity(0.15))
                            } else {
                                Circle().fill(.regularMaterial)
                            }
                        }
                    )
                    .overlay(
                        Circle().strokeBorder(
                            isActive ? Color.red.opacity(0.30) : Color.primary.opacity(0.10),
                            lineWidth: 0.5
                        )
                    )
            }
            .padding(16)
            .background(
                shape.fill(Color(nsColor: .controlBackgroundColor).opacity(0.72))
            )
            .overlay(
                shape.fill(isHovered ? Color.primary.opacity(0.04) : .clear)
            )
            .overlay(
                shape.strokeBorder(
                    isActive ? Color.red.opacity(0.45) : Color.primary.opacity(isHovered ? 0.24 : 0.14),
                    lineWidth: 1
                )
            )
            .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct AddScheduleTile: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .medium))
                Text("Add Schedule")
                    .font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(isHovered ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(
                Group {
                    if isHovered {
                        shape.fill(.ultraThinMaterial)
                    } else {
                        shape.fill(Color.clear)
                    }
                }
            )
            .overlay(
                shape.strokeBorder(
                    Color.primary.opacity(isHovered ? 0.30 : 0.16),
                    style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Limit Editor Sheet

struct LimitEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let existing: LimitRule?
    let onSave: (LimitRule) -> Void
    let onDelete: (() -> Void)?

    @State private var targetKind: TargetKind = .website
    @State private var domainInput: String = ""
    @State private var selectedApp: InstalledAppInfo?
    @State private var appSearch: String = ""
    @State private var installedApps: [InstalledAppInfo] = []
    @State private var mode: LimitMode = .byOpens
    @State private var dailyLimit: Int = 2

    var body: some View {
        let listShape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        VStack(alignment: .leading, spacing: 16) {
            Text(existing == nil ? "Add Limit" : "Edit Limit")
                .font(.title3.weight(.semibold))

            if existing == nil {
                Picker("Type", selection: $targetKind) {
                    Text("Website").tag(TargetKind.website)
                    Text("App").tag(TargetKind.app)
                }
                .pickerStyle(.segmented)

                VStack(alignment: .leading, spacing: 10) {
                    if targetKind == .website {
                        TextField("Domain (e.g. youtube.com)", text: $domainInput)
                            .textFieldStyle(.roundedBorder)
                        Text("Enter a domain name to block or limit in Safari.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        TextField("Search apps...", text: $appSearch)
                            .textFieldStyle(.roundedBorder)
                        List(filteredApps, selection: $selectedApp) { app in
                            HStack(spacing: 8) {
                                if let icon = TargetIconCache.shared.appIcon(bundleIdentifier: app.bundleIdentifier) {
                                    Image(nsImage: icon)
                                        .resizable()
                                        .aspectRatio(contentMode: .fit)
                                        .frame(width: 20, height: 20)
                                } else {
                                    Image(systemName: "app.fill")
                                        .frame(width: 20, height: 20)
                                }
                                Text(app.displayName)
                                Spacer()
                                Text(app.bundleIdentifier)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .tag(app)
                            .contentShape(Rectangle())
                            .onTapGesture { selectedApp = app }
                        }
                        .scrollContentBackground(.hidden)
                        .frame(height: 156)
                        .background(Color.primary.opacity(0.04), in: listShape)
                        .clipShape(listShape)
                        .overlay(
                            listShape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                        )
                    }
                }
                .frame(height: 196, alignment: .top)
            } else if let existing {
                HStack(spacing: 10) {
                    TargetIconView(target: existing.target, size: 28)
                    Text(existing.target.displayName)
                        .font(.headline)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("MODE")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                Picker("Mode", selection: $mode) {
                    Text("By opens").tag(LimitMode.byOpens)
                    Text("By duration").tag(LimitMode.byDuration)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            Stepper(
                value: $dailyLimit,
                in: 0...(mode == .byOpens ? 50 : 600),
                step: mode == .byOpens ? 1 : 5
            ) {
                if dailyLimit == 0 {
                    Text("Daily limit: 0 (Always blocked)")
                        .monospacedDigit()
                } else {
                    Text("Daily limit: \(dailyLimit) \(mode == .byOpens ? "opens" : "min")")
                        .monospacedDigit()
                }
            }

            HStack {
                if let onDelete {
                    Button("Delete", role: .destructive) {
                        onDelete()
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button("Confirm") {
                    guard let target = resolvedTarget else { return }
                    let rule = LimitRule(
                        id: existing?.id ?? UUID(),
                        target: target,
                        mode: mode,
                        dailyLimit: dailyLimit,
                        isEnabled: true
                    )
                    onSave(rule)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(resolvedTarget == nil)
            }
        }
        .padding(22)
        .frame(width: 410)
        .background(.regularMaterial)
        .onAppear {
            installedApps = InstalledAppInfo.scanInstalledApps()
            if let existing {
                targetKind = existing.target.kind
                mode = existing.mode
                dailyLimit = existing.dailyLimit
            }
        }
    }

    private var filteredApps: [InstalledAppInfo] {
        if appSearch.trimmingCharacters(in: .whitespaces).isEmpty {
            return installedApps
        }
        return installedApps.filter {
            $0.displayName.localizedCaseInsensitiveContains(appSearch)
                || $0.bundleIdentifier.localizedCaseInsensitiveContains(appSearch)
        }
    }

    private var resolvedTarget: RuleTarget? {
        if let existing { return existing.target }
        switch targetKind {
        case .website:
            let norm = RuleTarget.normalizeDomain(domainInput)
            guard !norm.isEmpty else { return nil }
            return RuleTarget(kind: .website, identifier: norm)
        case .app:
            guard let app = selectedApp else { return nil }
            return RuleTarget(kind: .app, identifier: app.bundleIdentifier, displayName: app.displayName)
        }
    }
}

// MARK: - Schedule Editor Sheet

struct ScheduleEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let existing: ScheduleRule?
    let availableTargets: [RuleTarget]
    let onSave: (ScheduleRule) -> Void
    let onDelete: (() -> Void)?

    @State private var name: String = "Bedtime"
    @State private var startHour: Int = 22
    @State private var startMin: Int = 30
    @State private var endHour: Int = 6
    @State private var endMin: Int = 30
    @State private var weekdays: Set<Int> = ScheduleRule.everyDay
    @State private var selectedTargets: Set<RuleTarget> = []
    @State private var pickerKind: TargetKind = .website
    @State private var extraDomain: String = ""
    @State private var appSearch: String = ""
    @State private var installedApps: [InstalledAppInfo] = []

    private let dayLabels: [(Int, String)] = [
        (2, "Mon"), (3, "Tue"), (4, "Wed"), (5, "Thu"), (6, "Fri"), (7, "Sat"), (1, "Sun")
    ]

    var body: some View {
        let listShape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        VStack(alignment: .leading, spacing: 16) {
            Text(existing == nil ? "Add Schedule" : "Edit Schedule")
                .font(.title3.weight(.semibold))

            TextField("Schedule name", text: $name)
                .textFieldStyle(.roundedBorder)

            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text("START")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        Picker("H", selection: $startHour) {
                            ForEach(0..<24, id: \.self) { Text(String(format: "%02d", $0)).tag($0) }
                        }.labelsHidden().frame(width: 60)
                        Text(":")
                        Picker("M", selection: $startMin) {
                            ForEach([0, 15, 30, 45], id: \.self) { Text(String(format: "%02d", $0)).tag($0) }
                        }.labelsHidden().frame(width: 60)
                    }
                }
                Spacer()
                VStack(alignment: .leading, spacing: 6) {
                    Text("END")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        Picker("H", selection: $endHour) {
                            ForEach(0..<24, id: \.self) { Text(String(format: "%02d", $0)).tag($0) }
                        }.labelsHidden().frame(width: 60)
                        Text(":")
                        Picker("M", selection: $endMin) {
                            ForEach([0, 15, 30, 45], id: \.self) { Text(String(format: "%02d", $0)).tag($0) }
                        }.labelsHidden().frame(width: 60)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    presetButton("Every day", target: ScheduleRule.everyDay)
                    presetButton("Weekdays", target: ScheduleRule.weekdays)
                    presetButton("Weekends", target: ScheduleRule.weekends)
                }

                HStack(spacing: 6) {
                    ForEach(dayLabels, id: \.0) { day, label in
                        let on = weekdays.contains(day)
                        let pillShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                        Button {
                            if on {
                                weekdays.remove(day)
                            } else {
                                weekdays.insert(day)
                            }
                        } label: {
                            Text(label)
                                .font(.caption.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .foregroundStyle(on ? Color.white : Color.primary)
                                .background(
                                    pillShape.fill(on ? Color.accentColor : Color.primary.opacity(0.07))
                                )
                                .overlay(
                                    pillShape.strokeBorder(
                                        on ? Color.clear : Color.primary.opacity(0.12),
                                        lineWidth: 0.5
                                    )
                                )
                                .contentShape(pillShape)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("APPS & WEBSITES")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                Picker("Type", selection: $pickerKind) {
                    Text("Website").tag(TargetKind.website)
                    Text("App").tag(TargetKind.app)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                VStack(alignment: .leading, spacing: 8) {
                    if pickerKind == .website {
                        HStack {
                            TextField("Domain (e.g. youtube.com)", text: $extraDomain)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { addWebsiteDomain() }
                            Button("Add", action: addWebsiteDomain)
                                .buttonStyle(.bordered)
                                .disabled(RuleTarget.normalizeDomain(extraDomain).isEmpty)
                        }

                        if !knownWebsites.isEmpty {
                            List(knownWebsites, id: \.self) { target in
                                let isSelected = selectedTargets.contains(target)
                                Button {
                                    if isSelected {
                                        selectedTargets.remove(target)
                                    } else {
                                        selectedTargets.insert(target)
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        TargetIconView(target: target, size: 18)
                                        Text(target.displayName)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            .scrollContentBackground(.hidden)
                            .frame(height: 130)
                            .background(Color.primary.opacity(0.04), in: listShape)
                            .clipShape(listShape)
                            .overlay(
                                listShape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                            )
                        } else {
                            Text("Enter any website domain above to add it to this schedule.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.top, 4)
                        }
                    } else {
                        TextField("Search apps...", text: $appSearch)
                            .textFieldStyle(.roundedBorder)

                        List(filteredApps) { app in
                            let target = RuleTarget(
                                kind: .app,
                                identifier: app.bundleIdentifier,
                                displayName: app.displayName
                            )
                            let isSelected = selectedTargets.contains(target)
                            Button {
                                if isSelected {
                                    selectedTargets.remove(target)
                                } else {
                                    selectedTargets.insert(target)
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    TargetIconView(target: target, size: 20)
                                    Text(app.displayName)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .scrollContentBackground(.hidden)
                        .frame(height: 130)
                        .background(Color.primary.opacity(0.04), in: listShape)
                        .clipShape(listShape)
                        .overlay(
                            listShape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                        )
                    }
                }
                .frame(height: 170, alignment: .top)

                Text("SELECTED (\(selectedTargets.count))")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)

                Group {
                    if selectedTargets.isEmpty {
                        Text("No apps or websites selected yet.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    } else {
                        List(sortedSelectedTargets, id: \.self) { target in
                            HStack(spacing: 8) {
                                TargetIconView(target: target, size: 18)
                                Text(target.displayName)
                                    .lineLimit(1)
                                Spacer()
                                Button {
                                    selectedTargets.remove(target)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Remove \(target.displayName)")
                            }
                        }
                        .scrollContentBackground(.hidden)
                    }
                }
                .frame(height: 84)
                .background(Color.primary.opacity(0.04), in: listShape)
                .clipShape(listShape)
                .overlay(
                    listShape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                )
            }

            HStack {
                if let onDelete {
                    Button("Delete", role: .destructive) {
                        onDelete()
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    let schedule = ScheduleRule(
                        id: existing?.id ?? UUID(),
                        name: name,
                        startMinute: startHour * 60 + startMin,
                        endMinute: endHour * 60 + endMin,
                        weekdays: weekdays,
                        targets: Array(selectedTargets),
                        isEnabled: true
                    )
                    onSave(schedule)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(weekdays.isEmpty || selectedTargets.isEmpty)
            }
        }
        .padding(22)
        .frame(width: 450)
        .background(.regularMaterial)
        .onAppear {
            installedApps = InstalledAppInfo.scanInstalledApps()
            if let existing {
                name = existing.name
                startHour = existing.startMinute / 60
                startMin = existing.startMinute % 60
                endHour = existing.endMinute / 60
                endMin = existing.endMinute % 60
                weekdays = existing.weekdays
                selectedTargets = Set(existing.targets)
            }
        }
    }

    private var knownWebsites: [RuleTarget] {
        Array(Set(availableTargets.filter { $0.kind == .website }).union(selectedTargets.filter { $0.kind == .website }))
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private var filteredApps: [InstalledAppInfo] {
        if appSearch.trimmingCharacters(in: .whitespaces).isEmpty {
            return installedApps
        }
        return installedApps.filter {
            $0.displayName.localizedCaseInsensitiveContains(appSearch)
                || $0.bundleIdentifier.localizedCaseInsensitiveContains(appSearch)
        }
    }

    private var sortedSelectedTargets: [RuleTarget] {
        selectedTargets.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private func addWebsiteDomain() {
        let norm = RuleTarget.normalizeDomain(extraDomain)
        if !norm.isEmpty {
            selectedTargets.insert(RuleTarget(kind: .website, identifier: norm))
            extraDomain = ""
        }
    }

    private func presetButton(_ title: String, target: Set<Int>) -> some View {
        let selected = weekdays == target
        let pillShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button {
            weekdays = target
        } label: {
            Text(title)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .background(
                    pillShape.fill(selected ? Color.accentColor : Color.primary.opacity(0.07))
                )
                .overlay(
                    pillShape.strokeBorder(
                        selected ? Color.clear : Color.primary.opacity(0.12),
                        lineWidth: 0.5
                    )
                )
                .contentShape(pillShape)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Settings Sheet

struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss

    let config: RuleConfig
    let onSave: (RuleConfig) -> Void

    @State private var pauseSeconds: Int = 10
    @State private var dailyResetHour: Int = 5
    @State private var cooldownSeconds: Int = 10

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Settings")
                .font(.title3.weight(.semibold))

            VStack(alignment: .leading, spacing: 12) {
                Stepper("Pause countdown: \(pauseSeconds)s", value: $pauseSeconds, in: 0...120, step: 5)
                    .monospacedDigit()
                Stepper("Daily reset hour: \(String(format: "%02d:00", dailyResetHour))", value: $dailyResetHour, in: 0...23)
                    .monospacedDigit()
                Stepper("Weakening cooldown: \(cooldownSeconds)s", value: $cooldownSeconds, in: 0...300, step: 5)
                    .monospacedDigit()
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    var updated = config
                    updated.pauseSeconds = pauseSeconds
                    updated.dailyResetHour = dailyResetHour
                    updated.cooldownSeconds = cooldownSeconds
                    onSave(updated)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 350)
        .background(.regularMaterial)
        .onAppear {
            pauseSeconds = config.pauseSeconds
            dailyResetHour = config.dailyResetHour
            cooldownSeconds = config.cooldownSeconds
        }
    }
}
