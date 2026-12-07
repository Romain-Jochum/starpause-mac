import Foundation

public struct RuleEngine: Sendable {
    public let calendar: Calendar

    public init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    // MARK: - Schedule Evaluation

    public func isScheduleActive(_ schedule: ScheduleRule, at date: Date) -> Bool {
        guard schedule.isEnabled else { return false }
        let comps = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        guard let weekday = comps.weekday, let hour = comps.hour, let minute = comps.minute else {
            return false
        }
        let minuteOfDay = hour * 60 + minute
        return isScheduleActive(schedule, weekday: weekday, minuteOfDay: minuteOfDay)
    }

    private func isScheduleActive(_ schedule: ScheduleRule, weekday: Int, minuteOfDay: Int) -> Bool {
        guard schedule.isEnabled else { return false }
        if schedule.startMinute == schedule.endMinute {
            return schedule.weekdays.contains(weekday)
        }
        if schedule.startMinute < schedule.endMinute {
            return schedule.weekdays.contains(weekday)
                && minuteOfDay >= schedule.startMinute
                && minuteOfDay < schedule.endMinute
        } else {
            // Overnight wrap (e.g. 22:30 -> 06:30)
            if minuteOfDay >= schedule.startMinute {
                return schedule.weekdays.contains(weekday)
            }
            if minuteOfDay < schedule.endMinute {
                let prevWeekday = weekday == 1 ? 7 : weekday - 1
                return schedule.weekdays.contains(prevWeekday)
            }
            return false
        }
    }

    public func activeSchedules(for target: RuleTarget? = nil, in config: RuleConfig, at date: Date) -> [ScheduleRule] {
        config.schedules.filter { schedule in
            guard isScheduleActive(schedule, at: date) else { return false }
            if let target {
                return schedule.targets.contains { $0.kind == target.kind && $0.identifier == target.identifier }
            }
            return true
        }
    }

    // MARK: - Heartbeat & Effective Blocked Domains

    public func isHeartbeatAlive(state: DaemonState, at date: Date) -> Bool {
        guard let last = state.lastHeartbeatAt else { return false }
        return date.timeIntervalSince(last) <= TimeInterval(state.config.heartbeatTimeoutSeconds)
    }

    public func effectiveBlockedDomains(state: DaemonState, at date: Date, heartbeatAlive: Bool? = nil) -> Set<String> {
        var watchedDomains = Set<String>()
        var limitedDomains = Set<String>()

        for rule in state.config.limits where rule.isEnabled && rule.target.kind == .website {
            let domain = RuleTarget.normalizeDomain(rule.target.identifier)
            if !domain.isEmpty {
                watchedDomains.insert(domain)
                limitedDomains.insert(domain)
            }
        }
        for schedule in state.config.schedules where schedule.isEnabled {
            for target in schedule.targets where target.kind == .website {
                let domain = RuleTarget.normalizeDomain(target.identifier)
                if !domain.isEmpty {
                    watchedDomains.insert(domain)
                }
            }
        }

        let alive = heartbeatAlive ?? isHeartbeatAlive(state: state, at: date)
        if !alive {
            // Fail-closed: all watched domains remain blocked when heartbeat is missing/stale
            return watchedDomains
        }

        var blocked = Set<String>()
        for domain in watchedDomains {
            let target = RuleTarget(kind: .website, identifier: domain)
            if !activeSchedules(for: target, in: state.config, at: date).isEmpty {
                blocked.insert(domain)
                continue
            }
            let hasActiveSession = state.activeSessions.contains {
                $0.target.kind == .website
                    && RuleTarget.normalizeDomain($0.target.identifier) == domain
                    && $0.isActive(at: date)
            }
            if hasActiveSession {
                continue
            }
            if limitedDomains.contains(domain) {
                blocked.insert(domain)
            }
        }
        return blocked
    }

    // MARK: - Block Status

    public func blockStatus(for target: RuleTarget, state: DaemonState, at date: Date) -> BlockStatus {
        if let schedule = activeSchedules(for: target, in: state.config, at: date).first {
            return .blockedBySchedule(schedule)
        }
        if let session = state.activeSessions.first(where: {
            $0.target.kind == target.kind
                && $0.target.identifier == target.identifier
                && $0.isActive(at: date)
        }) {
            return .activeSession(session)
        }
        if let rule = state.config.limits.first(where: {
            $0.isEnabled && $0.target.kind == target.kind && $0.target.identifier == target.identifier
        }) {
            let usage = state.dailyUsage[target.identifier] ?? DailyUsage()
            if rule.dailyLimit == 0 {
                return .dailyLimitReached(rule, usage)
            }
            switch rule.mode {
            case .byOpens:
                if usage.opensUsed >= rule.dailyLimit {
                    return .dailyLimitReached(rule, usage)
                }
            case .byDuration:
                if usage.minutesUsed >= rule.dailyLimit {
                    return .dailyLimitReached(rule, usage)
                }
            }
            return .requiresPause(rule, usage)
        }
        return .allowed
    }

    // MARK: - Daily Reset & Reconciliation

    public func logicalDayKey(for date: Date, resetHour: Int) -> String {
        let shifted = date.addingTimeInterval(-TimeInterval(resetHour * 3600))
        let comps = calendar.dateComponents([.year, .month, .day], from: shifted)
        let y = comps.year ?? 0
        let m = comps.month ?? 0
        let d = comps.day ?? 0
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    @discardableResult
    public func resetDailyUsageIfNeeded(state: inout DaemonState, at date: Date) -> Bool {
        let currentKey = logicalDayKey(for: date, resetHour: state.config.dailyResetHour)
        if state.lastResetDayKey != currentKey {
            state.dailyUsage = [:]
            state.lastResetDayKey = currentKey
            return true
        }
        return false
    }

    public func reconcile(state: inout DaemonState, at date: Date) {
        resetDailyUsageIfNeeded(state: &state, at: date)

        // Prune expired sessions and sessions whose target is now under an active schedule
        state.activeSessions.removeAll { session in
            !session.isActive(at: date) || !activeSchedules(for: session.target, in: state.config, at: date).isEmpty
        }

        // Pending config changes are NOT auto-applied; user must confirm via confirmPendingConfig(state:at:).
    }

    @discardableResult
    public func confirmPendingConfig(state: inout DaemonState, at date: Date) -> Bool {
        guard var pending = state.pendingConfigChange, date >= pending.appliesAt else {
            return false
        }
        pending.confirmationsDone += 1
        if pending.confirmationsDone >= pending.requiredConfirmations {
            state.config = pending.newConfig
            state.pendingConfigChange = nil
        } else {
            pending.appliesAt = date.addingTimeInterval(TimeInterval(state.config.cooldownSeconds))
            state.pendingConfigChange = pending
        }
        return true
    }

    // MARK: - Request Session

    public func requestSession(
        state: inout DaemonState,
        target: RuleTarget,
        durationMinutes: Int,
        at date: Date
    ) -> SessionRequestResult {
        reconcile(state: &state, at: date)

        guard durationMinutes > 0 else {
            return .deniedInvalidDuration
        }

        if let schedule = activeSchedules(for: target, in: state.config, at: date).first {
            return .deniedBySchedule(schedule)
        }

        var effectiveDuration = durationMinutes
        if let rule = state.config.limits.first(where: {
            $0.isEnabled && $0.target.kind == target.kind && $0.target.identifier == target.identifier
        }) {
            let usage = state.dailyUsage[target.identifier] ?? DailyUsage()
            if rule.dailyLimit == 0 {
                return .deniedDailyLimitReached
            }
            switch rule.mode {
            case .byOpens:
                if usage.opensUsed >= rule.dailyLimit {
                    return .deniedDailyLimitReached
                }
            case .byDuration:
                let remaining = rule.dailyLimit - usage.minutesUsed
                if remaining <= 0 {
                    return .deniedDailyLimitReached
                }
                effectiveDuration = min(durationMinutes, remaining)
            }
        }

        let session = ActiveSession(
            target: target,
            startedAt: date,
            expiresAt: date.addingTimeInterval(TimeInterval(effectiveDuration * 60))
        )
        state.activeSessions.removeAll { $0.target.kind == target.kind && $0.target.identifier == target.identifier }
        state.activeSessions.append(session)

        var usage = state.dailyUsage[target.identifier] ?? DailyUsage()
        usage.opensUsed += 1
        usage.minutesUsed += effectiveDuration
        state.dailyUsage[target.identifier] = usage

        return .granted(session)
    }

    // MARK: - Config Changes (Tighten vs Weaken)

    public func isWeakening(oldConfig: RuleConfig, newConfig: RuleConfig) -> Bool {
        if newConfig.pauseSeconds < oldConfig.pauseSeconds {
            return true
        }
        if newConfig.cooldownSeconds < oldConfig.cooldownSeconds {
            return true
        }

        // Check every enabled limit rule in oldConfig
        for oldRule in oldConfig.limits where oldRule.isEnabled {
            guard let newRule = newConfig.limits.first(where: {
                $0.isEnabled && $0.target.kind == oldRule.target.kind && $0.target.identifier == oldRule.target.identifier
            }) else {
                return true // Removed or disabled a limit
            }
            if newRule.mode != oldRule.mode || newRule.dailyLimit > oldRule.dailyLimit {
                return true
            }
        }

        // Check every enabled schedule rule in oldConfig
        let oldEnabledSchedules = oldConfig.schedules.filter(\.isEnabled)
        let newEnabledSchedules = newConfig.schedules.filter(\.isEnabled)
        for oldSchedule in oldEnabledSchedules {
            for target in oldSchedule.targets {
                let matchingNew = newEnabledSchedules.filter { sched in
                    sched.targets.contains { $0.kind == target.kind && $0.identifier == target.identifier }
                }
                if matchingNew.isEmpty {
                    return true
                }
                // Verify every minute covered by oldSchedule is still covered by at least one matching new schedule
                for weekday in 1...7 {
                    for minute in 0..<1440 {
                        if isScheduleActive(oldSchedule, weekday: weekday, minuteOfDay: minute) {
                            let stillCovered = matchingNew.contains {
                                isScheduleActive($0, weekday: weekday, minuteOfDay: minute)
                            }
                            if !stillCovered {
                                return true
                            }
                        }
                    }
                }
            }
        }

        return false
    }

    private func weakensActiveScheduleOrCoveredTarget(
        oldConfig: RuleConfig,
        newConfig: RuleConfig,
        at date: Date
    ) -> Bool {
        let currentlyActive = activeSchedules(in: oldConfig, at: date)
        guard !currentlyActive.isEmpty else { return false }

        if newConfig.pauseSeconds < oldConfig.pauseSeconds || newConfig.cooldownSeconds < oldConfig.cooldownSeconds {
            return true
        }

        let newEnabledSchedules = newConfig.schedules.filter(\.isEnabled)
        var coveredTargets = Set<RuleTarget>()

        for oldSchedule in currentlyActive {
            for target in oldSchedule.targets {
                coveredTargets.insert(target)
                let matchingNew = newEnabledSchedules.filter { sched in
                    sched.targets.contains { $0.kind == target.kind && $0.identifier == target.identifier }
                }
                if matchingNew.isEmpty {
                    return true
                }
                for weekday in 1...7 {
                    for minute in 0..<1440 {
                        if isScheduleActive(oldSchedule, weekday: weekday, minuteOfDay: minute) {
                            let stillCovered = matchingNew.contains {
                                isScheduleActive($0, weekday: weekday, minuteOfDay: minute)
                            }
                            if !stillCovered {
                                return true
                            }
                        }
                    }
                }
            }
        }

        for oldRule in oldConfig.limits where oldRule.isEnabled {
            let isCovered = coveredTargets.contains {
                $0.kind == oldRule.target.kind && $0.identifier == oldRule.target.identifier
            }
            guard isCovered else { continue }
            guard let newRule = newConfig.limits.first(where: {
                $0.isEnabled && $0.target.kind == oldRule.target.kind && $0.target.identifier == oldRule.target.identifier
            }) else {
                return true
            }
            if newRule.mode != oldRule.mode || newRule.dailyLimit > oldRule.dailyLimit {
                return true
            }
        }

        return false
    }

    public func applyOrQueueConfigChange(
        state: inout DaemonState,
        newConfig: RuleConfig,
        at date: Date
    ) -> ConfigChangeResult {
        if !isWeakening(oldConfig: state.config, newConfig: newConfig) {
            state.config = newConfig
            state.pendingConfigChange = nil
            return .appliedImmediately
        }

        let required = weakensActiveScheduleOrCoveredTarget(oldConfig: state.config, newConfig: newConfig, at: date) ? 3 : 1
        let appliesAt = date.addingTimeInterval(TimeInterval(state.config.cooldownSeconds))
        state.pendingConfigChange = PendingConfigChange(
            newConfig: newConfig,
            requestedAt: date,
            appliesAt: appliesAt,
            requiredConfirmations: required,
            confirmationsDone: 0
        )
        return .queuedWithCooldown
    }
}
