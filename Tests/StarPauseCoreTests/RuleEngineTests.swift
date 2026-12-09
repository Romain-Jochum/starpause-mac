import XCTest
@testable import StarPauseCore

final class RuleEngineTests: XCTestCase {
    private var calendar: Calendar!
    private var engine: RuleEngine!

    override func setUp() {
        super.setUp()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        calendar = cal
        engine = RuleEngine(calendar: cal)
    }

    private func makeDate(year: Int = 2026, month: Int = 12, day: Int = 7, hour: Int, minute: Int = 0, second: Int = 0) -> Date {
        // 2026-12-07 is a Monday (weekday == 2)
        let comps = DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )
        return calendar.date(from: comps)!
    }

    // MARK: - Domain Normalization

    func testDomainNormalization() {
        XCTAssertEqual(RuleTarget.normalizeDomain("https://www.YouTube.com/watch?v=123"), "youtube.com")
        XCTAssertEqual(RuleTarget.normalizeDomain("  HTTP://Reddit.com/r/swift  "), "reddit.com")
        XCTAssertEqual(RuleTarget.normalizeDomain("www.instagram.com:443/"), "instagram.com")
        XCTAssertEqual(RuleTarget.normalizeDomain("x.com"), "x.com")
    }

    // MARK: - Schedule Active (Same-day & Overnight)

    func testSameDaySchedule() {
        let target = RuleTarget(kind: .website, identifier: "youtube.com", displayName: "YouTube")
        let schedule = ScheduleRule(
            name: "Work Hours",
            startMinute: 9 * 60,
            endMinute: 17 * 60,
            weekdays: ScheduleRule.weekdays, // Mon-Fri (2..6)
            targets: [target]
        )

        // Monday 08:59 -> false
        XCTAssertFalse(engine.isScheduleActive(schedule, at: makeDate(day: 7, hour: 8, minute: 59)))
        // Monday 09:00 -> true
        XCTAssertTrue(engine.isScheduleActive(schedule, at: makeDate(day: 7, hour: 9, minute: 0)))
        // Monday 16:59 -> true
        XCTAssertTrue(engine.isScheduleActive(schedule, at: makeDate(day: 7, hour: 16, minute: 59)))
        // Monday 17:00 -> false
        XCTAssertFalse(engine.isScheduleActive(schedule, at: makeDate(day: 7, hour: 17, minute: 0)))
        // Sunday 2026-12-06 12:00 -> false (weekend)
        XCTAssertFalse(engine.isScheduleActive(schedule, at: makeDate(day: 6, hour: 12, minute: 0)))
    }

    func testOvernightScheduleWrap() {
        let target = RuleTarget(kind: .website, identifier: "reddit.com", displayName: "Reddit")
        // Bedtime: 22:30 -> 06:30 on Monday only (weekday 2)
        let schedule = ScheduleRule(
            name: "Bedtime",
            startMinute: 22 * 60 + 30,
            endMinute: 6 * 60 + 30,
            weekdays: [2], // Monday
            targets: [target]
        )

        // Monday 22:29 -> false
        XCTAssertFalse(engine.isScheduleActive(schedule, at: makeDate(day: 7, hour: 22, minute: 29)))
        // Monday 22:30 -> true
        XCTAssertTrue(engine.isScheduleActive(schedule, at: makeDate(day: 7, hour: 22, minute: 30)))
        // Tuesday 02:00 -> true (spillover from Monday night)
        XCTAssertTrue(engine.isScheduleActive(schedule, at: makeDate(day: 8, hour: 2, minute: 0)))
        // Tuesday 06:29 -> true
        XCTAssertTrue(engine.isScheduleActive(schedule, at: makeDate(day: 8, hour: 6, minute: 29)))
        // Tuesday 06:30 -> false
        XCTAssertFalse(engine.isScheduleActive(schedule, at: makeDate(day: 8, hour: 6, minute: 30)))
        // Monday 02:00 -> false (Sunday was not in weekdays)
        XCTAssertFalse(engine.isScheduleActive(schedule, at: makeDate(day: 7, hour: 2, minute: 0)))
    }

    // MARK: - Effective Blocked Domains & Fail-Closed Heartbeat

    func testEffectiveBlockedDomainsFailClosedWhenHeartbeatMissing() {
        let yt = RuleTarget(kind: .website, identifier: "youtube.com", displayName: "YouTube")
        let reddit = RuleTarget(kind: .website, identifier: "reddit.com", displayName: "Reddit")
        let config = RuleConfig(
            limits: [LimitRule(target: yt, mode: .byOpens, dailyLimit: 2)],
            schedules: [ScheduleRule(name: "Night", startMinute: 22 * 60, endMinute: 6 * 60, weekdays: ScheduleRule.everyDay, targets: [reddit])]
        )
        let now = makeDate(day: 7, hour: 12, minute: 0)
        var state = DaemonState.initial(config: config, at: now, calendar: calendar)
        // Even with an active session for youtube, missing heartbeat fails closed
        state.activeSessions = [ActiveSession(target: yt, startedAt: now, expiresAt: now.addingTimeInterval(300))]
        state.lastHeartbeatAt = nil

        let blocked = engine.effectiveBlockedDomains(state: state, at: now)
        XCTAssertEqual(blocked, Set(["youtube.com", "reddit.com"]))
    }

    func testEffectiveBlockedDomainsWithAliveHeartbeatAndActiveSession() {
        let yt = RuleTarget(kind: .website, identifier: "youtube.com", displayName: "YouTube")
        let reddit = RuleTarget(kind: .website, identifier: "reddit.com", displayName: "Reddit")
        let config = RuleConfig(
            limits: [LimitRule(target: yt, mode: .byOpens, dailyLimit: 2)],
            schedules: [ScheduleRule(name: "Night", startMinute: 22 * 60, endMinute: 6 * 60, weekdays: ScheduleRule.everyDay, targets: [reddit])]
        )
        let now = makeDate(day: 7, hour: 12, minute: 0)
        var state = DaemonState.initial(config: config, at: now, calendar: calendar)
        state.lastHeartbeatAt = now.addingTimeInterval(-5) // alive (< 15s)
        state.activeSessions = [ActiveSession(target: yt, startedAt: now, expiresAt: now.addingTimeInterval(300))]

        // YouTube has active session, Reddit schedule is inactive -> nothing blocked
        XCTAssertEqual(engine.effectiveBlockedDomains(state: state, at: now), Set())

        // After session expires -> YouTube is blocked again
        let later = now.addingTimeInterval(301)
        state.lastHeartbeatAt = later.addingTimeInterval(-2)
        XCTAssertEqual(engine.effectiveBlockedDomains(state: state, at: later), Set(["youtube.com"]))
    }

    // MARK: - Request Session (Opens & Duration & Zero Limit)

    func testRequestSessionByOpens() {
        let yt = RuleTarget(kind: .website, identifier: "youtube.com", displayName: "YouTube")
        let config = RuleConfig(limits: [LimitRule(target: yt, mode: .byOpens, dailyLimit: 2)])
        let now = makeDate(day: 7, hour: 10, minute: 0)
        var state = DaemonState.initial(config: config, at: now, calendar: calendar)

        // Open 1 -> granted
        let r1 = engine.requestSession(state: &state, target: yt, durationMinutes: 5, at: now)
        guard case .granted(let s1) = r1 else { return XCTFail("Expected granted, got \(r1)") }
        XCTAssertEqual(s1.expiresAt, now.addingTimeInterval(5 * 60))
        XCTAssertEqual(state.dailyUsage[yt.identifier]?.opensUsed, 1)

        // Open 2 -> granted
        let t2 = now.addingTimeInterval(600)
        let r2 = engine.requestSession(state: &state, target: yt, durationMinutes: 10, at: t2)
        guard case .granted = r2 else { return XCTFail("Expected granted, got \(r2)") }
        XCTAssertEqual(state.dailyUsage[yt.identifier]?.opensUsed, 2)

        // Open 3 -> denied
        let t3 = now.addingTimeInterval(1500)
        let r3 = engine.requestSession(state: &state, target: yt, durationMinutes: 5, at: t3)
        XCTAssertEqual(r3, .deniedDailyLimitReached)
    }

    func testRequestSessionByDurationCapsAtRemaining() {
        let yt = RuleTarget(kind: .website, identifier: "youtube.com", displayName: "YouTube")
        let config = RuleConfig(limits: [LimitRule(target: yt, mode: .byDuration, dailyLimit: 12)])
        let now = makeDate(day: 7, hour: 10, minute: 0)
        var state = DaemonState.initial(config: config, at: now, calendar: calendar)

        let r1 = engine.requestSession(state: &state, target: yt, durationMinutes: 10, at: now)
        guard case .granted(let s1) = r1 else { return XCTFail("Expected granted") }
        XCTAssertEqual(s1.expiresAt, now.addingTimeInterval(10 * 60))

        // Request 10 more, only 2 remaining -> capped at 2 min
        let t2 = now.addingTimeInterval(700)
        let r2 = engine.requestSession(state: &state, target: yt, durationMinutes: 10, at: t2)
        guard case .granted(let s2) = r2 else { return XCTFail("Expected granted") }
        XCTAssertEqual(s2.expiresAt, t2.addingTimeInterval(2 * 60))
        XCTAssertEqual(state.dailyUsage[yt.identifier]?.minutesUsed, 12)

        // Next request -> denied
        let r3 = engine.requestSession(state: &state, target: yt, durationMinutes: 5, at: t2.addingTimeInterval(200))
        XCTAssertEqual(r3, .deniedDailyLimitReached)
    }

    func testRequestSessionZeroLimitAlwaysBlocked() {
        let ig = RuleTarget(kind: .website, identifier: "instagram.com", displayName: "Instagram")
        let config = RuleConfig(limits: [LimitRule(target: ig, mode: .byOpens, dailyLimit: 0)])
        let now = makeDate(day: 7, hour: 10, minute: 0)
        var state = DaemonState.initial(config: config, at: now, calendar: calendar)

        let r = engine.requestSession(state: &state, target: ig, durationMinutes: 5, at: now)
        XCTAssertEqual(r, .deniedDailyLimitReached)
    }

    func testRequestSessionDeniedDuringActiveSchedule() {
        let yt = RuleTarget(kind: .website, identifier: "youtube.com", displayName: "YouTube")
        let schedule = ScheduleRule(name: "Bedtime", startMinute: 22 * 60, endMinute: 6 * 60, weekdays: ScheduleRule.everyDay, targets: [yt])
        let config = RuleConfig(
            limits: [LimitRule(target: yt, mode: .byOpens, dailyLimit: 5)],
            schedules: [schedule]
        )
        let now = makeDate(day: 7, hour: 23, minute: 0)
        var state = DaemonState.initial(config: config, at: now, calendar: calendar)

        let r = engine.requestSession(state: &state, target: yt, durationMinutes: 5, at: now)
        XCTAssertEqual(r, .deniedBySchedule(schedule))
    }

    // MARK: - Daily Reset at 05:00

    func testDailyResetAtFiveAM() {
        let yt = RuleTarget(kind: .website, identifier: "youtube.com", displayName: "YouTube")
        let config = RuleConfig(limits: [LimitRule(target: yt, mode: .byOpens, dailyLimit: 1)], dailyResetHour: 5)
        let beforeMidnight = makeDate(day: 7, hour: 23, minute: 0)
        var state = DaemonState.initial(config: config, at: beforeMidnight, calendar: calendar)
        _ = engine.requestSession(state: &state, target: yt, durationMinutes: 5, at: beforeMidnight)
        XCTAssertEqual(state.dailyUsage[yt.identifier]?.opensUsed, 1)

        // 04:59 next day -> still same logical day, NOT reset
        let at0459 = makeDate(day: 8, hour: 4, minute: 59)
        XCTAssertFalse(engine.resetDailyUsageIfNeeded(state: &state, at: at0459))
        XCTAssertEqual(state.dailyUsage[yt.identifier]?.opensUsed, 1)

        // 05:00 next day -> resets!
        let at0500 = makeDate(day: 8, hour: 5, minute: 0)
        XCTAssertTrue(engine.resetDailyUsageIfNeeded(state: &state, at: at0500))
        XCTAssertTrue(state.dailyUsage.isEmpty)
    }

    // MARK: - Config Change (Tighten vs Weaken vs Active Schedule)

    func testConfigChangeTightenAppliesImmediately() {
        let yt = RuleTarget(kind: .website, identifier: "youtube.com", displayName: "YouTube")
        let oldConfig = RuleConfig(limits: [LimitRule(target: yt, mode: .byOpens, dailyLimit: 3)], pauseSeconds: 10)
        let newConfig = RuleConfig(limits: [LimitRule(target: yt, mode: .byOpens, dailyLimit: 1)], pauseSeconds: 15)
        let now = makeDate(day: 7, hour: 12, minute: 0)
        var state = DaemonState.initial(config: oldConfig, at: now, calendar: calendar)

        let result = engine.applyOrQueueConfigChange(state: &state, newConfig: newConfig, at: now)
        XCTAssertEqual(result, .appliedImmediately)
        XCTAssertEqual(state.config, newConfig)
        XCTAssertNil(state.pendingConfigChange)
    }

    func testConfigChangeWeakenActiveScheduleRequiresThreeConfirmations() {
        let yt = RuleTarget(kind: .website, identifier: "youtube.com", displayName: "YouTube")
        let reddit = RuleTarget(kind: .website, identifier: "reddit.com", displayName: "Reddit")
        let schedule = ScheduleRule(name: "Bedtime", startMinute: 22 * 60, endMinute: 6 * 60, weekdays: ScheduleRule.everyDay, targets: [yt])
        let oldConfig = RuleConfig(
            limits: [
                LimitRule(target: yt, mode: .byOpens, dailyLimit: 1),
                LimitRule(target: reddit, mode: .byOpens, dailyLimit: 1)
            ],
            schedules: [schedule]
        )
        let now = makeDate(day: 7, hour: 23, minute: 0)

        // 1. Weakening a target covered by an active schedule requires 3 confirmations
        var state = DaemonState.initial(config: oldConfig, at: now, calendar: calendar)
        let weakenCovered = RuleConfig(
            limits: [
                LimitRule(target: yt, mode: .byOpens, dailyLimit: 5),
                LimitRule(target: reddit, mode: .byOpens, dailyLimit: 1)
            ],
            schedules: [schedule]
        )
        let r1 = engine.applyOrQueueConfigChange(state: &state, newConfig: weakenCovered, at: now)
        XCTAssertEqual(r1, .queuedWithCooldown)
        XCTAssertEqual(state.pendingConfigChange?.requiredConfirmations, 3)
        XCTAssertEqual(state.pendingConfigChange?.confirmationsDone, 0)

        // Confirm 1/3 at +10s
        let t1 = now.addingTimeInterval(10)
        XCTAssertTrue(engine.confirmPendingConfig(state: &state, at: t1))
        XCTAssertEqual(state.config, oldConfig)
        XCTAssertEqual(state.pendingConfigChange?.confirmationsDone, 1)
        XCTAssertEqual(state.pendingConfigChange?.appliesAt, t1.addingTimeInterval(10))

        // Too early for 2/3
        XCTAssertFalse(engine.confirmPendingConfig(state: &state, at: t1.addingTimeInterval(9)))

        // Confirm 2/3 at t1+10s
        let t2 = t1.addingTimeInterval(10)
        XCTAssertTrue(engine.confirmPendingConfig(state: &state, at: t2))
        XCTAssertEqual(state.config, oldConfig)
        XCTAssertEqual(state.pendingConfigChange?.confirmationsDone, 2)

        // Confirm 3/3 at t2+10s -> applies!
        let t3 = t2.addingTimeInterval(10)
        XCTAssertTrue(engine.confirmPendingConfig(state: &state, at: t3))
        XCTAssertEqual(state.config, weakenCovered)
        XCTAssertNil(state.pendingConfigChange)

        // 2. Weakening an UNRELATED target while schedule is active only requires 1 confirmation
        var state2 = DaemonState.initial(config: oldConfig, at: now, calendar: calendar)
        let weakenUnrelated = RuleConfig(
            limits: [
                LimitRule(target: yt, mode: .byOpens, dailyLimit: 1),
                LimitRule(target: reddit, mode: .byOpens, dailyLimit: 5)
            ],
            schedules: [schedule]
        )
        let r2 = engine.applyOrQueueConfigChange(state: &state2, newConfig: weakenUnrelated, at: now)
        XCTAssertEqual(r2, .queuedWithCooldown)
        XCTAssertEqual(state2.pendingConfigChange?.requiredConfirmations, 1)
    }

    func testConfigChangeWeakenQueuedWithCooldownAndRequiresExplicitConfirm() {
        let yt = RuleTarget(kind: .website, identifier: "youtube.com", displayName: "YouTube")
        let oldConfig = RuleConfig(limits: [LimitRule(target: yt, mode: .byOpens, dailyLimit: 1)])
        XCTAssertEqual(oldConfig.cooldownSeconds, 10)
        let newConfig = RuleConfig(limits: [LimitRule(target: yt, mode: .byOpens, dailyLimit: 5)])
        let now = makeDate(day: 7, hour: 12, minute: 0)
        var state = DaemonState.initial(config: oldConfig, at: now, calendar: calendar)

        let result = engine.applyOrQueueConfigChange(state: &state, newConfig: newConfig, at: now)
        XCTAssertEqual(result, .queuedWithCooldown)
        XCTAssertEqual(state.config, oldConfig)
        XCTAssertEqual(state.pendingConfigChange?.appliesAt, now.addingTimeInterval(10))

        // 9 seconds later -> confirm fails
        XCTAssertFalse(engine.confirmPendingConfig(state: &state, at: now.addingTimeInterval(9)))
        XCTAssertEqual(state.config, oldConfig)
        XCTAssertNotNil(state.pendingConfigChange)

        // 10 seconds later -> reconcile does NOT auto-apply
        engine.reconcile(state: &state, at: now.addingTimeInterval(10))
        XCTAssertEqual(state.config, oldConfig)
        XCTAssertNotNil(state.pendingConfigChange)

        // Explicit confirm succeeds at 10 seconds
        XCTAssertTrue(engine.confirmPendingConfig(state: &state, at: now.addingTimeInterval(10)))
        XCTAssertEqual(state.config, newConfig)
        XCTAssertNil(state.pendingConfigChange)

        // Confirming again when nothing is pending returns false
        XCTAssertFalse(engine.confirmPendingConfig(state: &state, at: now.addingTimeInterval(11)))
    }

    func testRuleConfigDecodesLegacyCooldownMinutesToDefaultTenSeconds() throws {
        let json = """
        {"limits":[],"schedules":[],"pauseSeconds":10,"dailyResetHour":5,"cooldownMinutes":15,"heartbeatTimeoutSeconds":15}
        """
        let decoded = try JSONDecoder().decode(RuleConfig.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.cooldownSeconds, 10)
    }

    // MARK: - DaemonState UI Equivalence

    func testDaemonStateUIEquivalenceIgnoresLastHeartbeatAt() {
        let now = makeDate(day: 7, hour: 12, minute: 0)
        let yt = RuleTarget(kind: .website, identifier: "youtube.com", displayName: "YouTube")
        let base = DaemonState(
            config: RuleConfig(limits: [LimitRule(target: yt, mode: .byOpens, dailyLimit: 2)]),
            activeSessions: [ActiveSession(target: yt, startedAt: now, expiresAt: now.addingTimeInterval(300))],
            dailyUsage: [yt.identifier: DailyUsage(opensUsed: 1, minutesUsed: 5)],
            lastResetDayKey: "2026-12-07",
            lastHeartbeatAt: nil,
            pendingConfigChange: nil
        )

        var withHeartbeat = base
        withHeartbeat.lastHeartbeatAt = now
        XCTAssertTrue(base.isUIEquivalent(to: withHeartbeat))
        XCTAssertTrue(withHeartbeat.isUIEquivalent(to: base))

        var withLaterHeartbeat = base
        withLaterHeartbeat.lastHeartbeatAt = now.addingTimeInterval(5)
        XCTAssertTrue(withHeartbeat.isUIEquivalent(to: withLaterHeartbeat))
    }

    func testDaemonStateUIEquivalenceDetectsUIRelatedDifferences() {
        let now = makeDate(day: 7, hour: 12, minute: 0)
        let yt = RuleTarget(kind: .website, identifier: "youtube.com", displayName: "YouTube")
        let base = DaemonState(
            config: RuleConfig(limits: [LimitRule(target: yt, mode: .byOpens, dailyLimit: 2)]),
            activeSessions: [ActiveSession(target: yt, startedAt: now, expiresAt: now.addingTimeInterval(300))],
            dailyUsage: [yt.identifier: DailyUsage(opensUsed: 1, minutesUsed: 5)],
            lastResetDayKey: "2026-12-07",
            lastHeartbeatAt: now,
            pendingConfigChange: nil
        )

        var diffConfig = base
        diffConfig.config.pauseSeconds = 20
        XCTAssertFalse(base.isUIEquivalent(to: diffConfig))

        var diffSessions = base
        diffSessions.activeSessions = []
        XCTAssertFalse(base.isUIEquivalent(to: diffSessions))

        var diffUsage = base
        diffUsage.dailyUsage[yt.identifier] = DailyUsage(opensUsed: 2, minutesUsed: 5)
        XCTAssertFalse(base.isUIEquivalent(to: diffUsage))

        var diffDayKey = base
        diffDayKey.lastResetDayKey = "2026-12-08"
        XCTAssertFalse(base.isUIEquivalent(to: diffDayKey))

        var diffPending = base
        diffPending.pendingConfigChange = PendingConfigChange(
            newConfig: RuleConfig(pauseSeconds: 5),
            requestedAt: now,
            appliesAt: now.addingTimeInterval(10)
        )
        XCTAssertFalse(base.isUIEquivalent(to: diffPending))
    }
}
