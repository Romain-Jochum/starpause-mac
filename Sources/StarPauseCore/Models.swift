import Foundation

public enum TargetKind: String, Codable, Hashable, Sendable {
    case website
    case app
}

public enum LimitMode: String, Codable, Hashable, Sendable {
    case byOpens
    case byDuration
}

public struct RuleTarget: Codable, Hashable, Sendable {
    public let kind: TargetKind
    public let identifier: String
    public let displayName: String

    public init(kind: TargetKind, identifier: String, displayName: String? = nil) {
        self.kind = kind
        let normalized = kind == .website ? Self.normalizeDomain(identifier) : identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        self.identifier = normalized
        self.displayName = displayName ?? normalized
    }

    public static func normalizeDomain(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let schemeRange = value.range(of: "://") {
            value = String(value[schemeRange.upperBound...])
        }
        if let slashIndex = value.firstIndex(of: "/") {
            value = String(value[..<slashIndex])
        }
        if let queryIndex = value.firstIndex(of: "?") {
            value = String(value[..<queryIndex])
        }
        if let colonIndex = value.firstIndex(of: ":") {
            value = String(value[..<colonIndex])
        }
        while value.hasPrefix("www.") {
            value = String(value.dropFirst(4))
        }
        while value.hasSuffix(".") {
            value = String(value.dropLast())
        }
        return value
    }
}

public struct LimitRule: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var target: RuleTarget
    public var mode: LimitMode
    public var dailyLimit: Int
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        target: RuleTarget,
        mode: LimitMode = .byOpens,
        dailyLimit: Int = 2,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.target = target
        self.mode = mode
        self.dailyLimit = max(0, dailyLimit)
        self.isEnabled = isEnabled
    }
}

public struct ScheduleRule: Codable, Hashable, Identifiable, Sendable {
    /// Apple Calendar weekday convention: 1 = Sunday, 2 = Monday, ..., 7 = Saturday
    public static let everyDay: Set<Int> = Set(1...7)
    public static let weekdays: Set<Int> = Set(2...6)
    public static let weekends: Set<Int> = [1, 7]

    public var id: UUID
    public var name: String
    /// Minutes since midnight (0...1439)
    public var startMinute: Int
    /// Minutes since midnight (0...1439). If endMinute < startMinute, wraps overnight.
    public var endMinute: Int
    /// Calendar weekday integers (1 = Sun ... 7 = Sat)
    public var weekdays: Set<Int>
    public var targets: [RuleTarget]
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        startMinute: Int,
        endMinute: Int,
        weekdays: Set<Int> = ScheduleRule.everyDay,
        targets: [RuleTarget] = [],
        isEnabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.startMinute = ((startMinute % 1440) + 1440) % 1440
        self.endMinute = ((endMinute % 1440) + 1440) % 1440
        self.weekdays = weekdays
        self.targets = targets
        self.isEnabled = isEnabled
    }

    public var isOvernight: Bool {
        endMinute < startMinute
    }
}

public struct RuleConfig: Codable, Equatable, Sendable {
    public var limits: [LimitRule]
    public var schedules: [ScheduleRule]
    public var pauseSeconds: Int
    public var dailyResetHour: Int
    public var cooldownSeconds: Int
    public var heartbeatTimeoutSeconds: Int

    public init(
        limits: [LimitRule] = [],
        schedules: [ScheduleRule] = [],
        pauseSeconds: Int = 10,
        dailyResetHour: Int = 5,
        cooldownSeconds: Int = 10,
        heartbeatTimeoutSeconds: Int = 15
    ) {
        self.limits = limits
        self.schedules = schedules
        self.pauseSeconds = max(0, pauseSeconds)
        self.dailyResetHour = ((dailyResetHour % 24) + 24) % 24
        self.cooldownSeconds = max(0, cooldownSeconds)
        self.heartbeatTimeoutSeconds = max(1, heartbeatTimeoutSeconds)
    }

    public static let `default` = RuleConfig()

    private enum CodingKeys: String, CodingKey {
        case limits
        case schedules
        case pauseSeconds
        case dailyResetHour
        case cooldownSeconds
        case cooldownMinutes
        case heartbeatTimeoutSeconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.limits = try container.decodeIfPresent([LimitRule].self, forKey: .limits) ?? []
        self.schedules = try container.decodeIfPresent([ScheduleRule].self, forKey: .schedules) ?? []
        self.pauseSeconds = max(0, try container.decodeIfPresent(Int.self, forKey: .pauseSeconds) ?? 10)
        let rawResetHour = try container.decodeIfPresent(Int.self, forKey: .dailyResetHour) ?? 5
        self.dailyResetHour = ((rawResetHour % 24) + 24) % 24
        if let seconds = try container.decodeIfPresent(Int.self, forKey: .cooldownSeconds) {
            self.cooldownSeconds = max(0, seconds)
        } else {
            self.cooldownSeconds = 10
        }
        self.heartbeatTimeoutSeconds = max(1, try container.decodeIfPresent(Int.self, forKey: .heartbeatTimeoutSeconds) ?? 15)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(limits, forKey: .limits)
        try container.encode(schedules, forKey: .schedules)
        try container.encode(pauseSeconds, forKey: .pauseSeconds)
        try container.encode(dailyResetHour, forKey: .dailyResetHour)
        try container.encode(cooldownSeconds, forKey: .cooldownSeconds)
        try container.encode(heartbeatTimeoutSeconds, forKey: .heartbeatTimeoutSeconds)
    }
}

public struct ActiveSession: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var target: RuleTarget
    public var startedAt: Date
    public var expiresAt: Date

    public init(id: UUID = UUID(), target: RuleTarget, startedAt: Date, expiresAt: Date) {
        self.id = id
        self.target = target
        self.startedAt = startedAt
        self.expiresAt = expiresAt
    }

    public func isActive(at now: Date) -> Bool {
        now >= startedAt && now < expiresAt
    }

    public func remainingSeconds(at now: Date) -> Int {
        max(0, Int(ceil(expiresAt.timeIntervalSince(now))))
    }
}

public struct DailyUsage: Codable, Equatable, Sendable {
    public var opensUsed: Int
    public var minutesUsed: Int

    public init(opensUsed: Int = 0, minutesUsed: Int = 0) {
        self.opensUsed = opensUsed
        self.minutesUsed = minutesUsed
    }
}

public struct PendingConfigChange: Codable, Equatable, Sendable {
    public var newConfig: RuleConfig
    public var requestedAt: Date
    public var appliesAt: Date
    public var requiredConfirmations: Int
    public var confirmationsDone: Int

    public init(
        newConfig: RuleConfig,
        requestedAt: Date,
        appliesAt: Date,
        requiredConfirmations: Int = 1,
        confirmationsDone: Int = 0
    ) {
        self.newConfig = newConfig
        self.requestedAt = requestedAt
        self.appliesAt = appliesAt
        self.requiredConfirmations = max(1, requiredConfirmations)
        self.confirmationsDone = max(0, confirmationsDone)
    }

    private enum CodingKeys: String, CodingKey {
        case newConfig
        case requestedAt
        case appliesAt
        case requiredConfirmations
        case confirmationsDone
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.newConfig = try container.decode(RuleConfig.self, forKey: .newConfig)
        self.requestedAt = try container.decode(Date.self, forKey: .requestedAt)
        self.appliesAt = try container.decode(Date.self, forKey: .appliesAt)
        self.requiredConfirmations = max(1, try container.decodeIfPresent(Int.self, forKey: .requiredConfirmations) ?? 1)
        self.confirmationsDone = max(0, try container.decodeIfPresent(Int.self, forKey: .confirmationsDone) ?? 0)
    }
}

public struct DaemonState: Codable, Equatable, Sendable {
    public var config: RuleConfig
    public var activeSessions: [ActiveSession]
    public var dailyUsage: [String: DailyUsage]
    public var lastResetDayKey: String
    public var lastHeartbeatAt: Date?
    public var pendingConfigChange: PendingConfigChange?

    public init(
        config: RuleConfig = .default,
        activeSessions: [ActiveSession] = [],
        dailyUsage: [String: DailyUsage] = [:],
        lastResetDayKey: String,
        lastHeartbeatAt: Date? = nil,
        pendingConfigChange: PendingConfigChange? = nil
    ) {
        self.config = config
        self.activeSessions = activeSessions
        self.dailyUsage = dailyUsage
        self.lastResetDayKey = lastResetDayKey
        self.lastHeartbeatAt = lastHeartbeatAt
        self.pendingConfigChange = pendingConfigChange
    }

    public static func initial(
        config: RuleConfig = .default,
        at now: Date = Date(),
        calendar: Calendar = .current
    ) -> DaemonState {
        let engine = RuleEngine(calendar: calendar)
        return DaemonState(
            config: config,
            activeSessions: [],
            dailyUsage: [:],
            lastResetDayKey: engine.logicalDayKey(for: now, resetHour: config.dailyResetHour),
            lastHeartbeatAt: nil,
            pendingConfigChange: nil
        )
    }

    public func isUIEquivalent(to other: DaemonState) -> Bool {
        config == other.config
            && activeSessions == other.activeSessions
            && dailyUsage == other.dailyUsage
            && lastResetDayKey == other.lastResetDayKey
            && pendingConfigChange == other.pendingConfigChange
    }
}

public enum BlockStatus: Codable, Equatable, Sendable {
    case allowed
    case activeSession(ActiveSession)
    case blockedBySchedule(ScheduleRule)
    case dailyLimitReached(LimitRule, DailyUsage)
    case requiresPause(LimitRule, DailyUsage)
}

public enum ConfigChangeResult: String, Codable, Equatable, Sendable {
    case appliedImmediately
    case queuedWithCooldown
    case rejectedDuringSchedule
}

public enum SessionRequestResult: Equatable, Sendable {
    case granted(ActiveSession)
    case deniedBySchedule(ScheduleRule)
    case deniedDailyLimitReached
    case deniedInvalidDuration
}

public enum IPCRequest: Codable, Equatable, Sendable {
    case status
    case heartbeat
    case requestSession(target: RuleTarget, durationMinutes: Int)
    case endSession(targetIdentifier: String)
    case updateConfig(RuleConfig)
    case confirmPendingConfig
    case cancelPendingConfig
}

public struct IPCResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var message: String?
    public var state: DaemonState?
    public var session: ActiveSession?
    public var configChangeStatus: ConfigChangeResult?
    public var blockedDomains: [String]?

    public init(
        ok: Bool,
        message: String? = nil,
        state: DaemonState? = nil,
        session: ActiveSession? = nil,
        configChangeStatus: ConfigChangeResult? = nil,
        blockedDomains: [String]? = nil
    ) {
        self.ok = ok
        self.message = message
        self.state = state
        self.session = session
        self.configChangeStatus = configChangeStatus
        self.blockedDomains = blockedDomains
    }
}
