import Foundation

enum ByteFormat {
    private static let compactUnits: [(scale: Double, suffix: String)] = [
        (1_000_000_000, "G"),
        (1_000_000, "M"),
        (1_000, "K"),
    ]

    private static let rateUnits: [(scale: Double, suffix: String)] = [
        (1_000_000_000, "GB/s"),
        (1_000_000, "MB/s"),
        (1_000, "KB/s"),
    ]

    private static let totalUnits: [(scale: Double, suffix: String)] = [
        (1_000_000_000, "GB"),
        (1_000_000, "MB"),
        (1_000, "KB"),
    ]

    static func compactRate(_ bytesPerSecond: Double) -> String {
        let value = max(0, bytesPerSecond)
        guard value >= 1 else { return "0" }
        guard value >= 1_000 else { return "\(Int(value.rounded()))B" }
        return scaled(value, units: compactUnits, separator: "")
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        let value = max(0, bytesPerSecond)
        guard value >= 1_000 else { return "\(Int(value.rounded())) B/s" }
        return scaled(value, units: rateUnits, separator: " ")
    }

    static func bytes(_ count: Double) -> String {
        let value = max(0, count)
        guard value >= 1_000 else { return "\(Int(value.rounded())) B" }
        return scaled(value, units: totalUnits, separator: " ", decimalBelow: 100)
    }

    private static func scaled(
        _ value: Double,
        units: [(scale: Double, suffix: String)],
        separator: String,
        decimalBelow: Double = 10
    ) -> String {
        for (index, unit) in units.enumerated() where value >= unit.scale {
            let scaled = value / unit.scale
            if scaled >= 999.5, index > 0 {
                let bigger = units[index - 1]
                return human(value / bigger.scale, decimalBelow: decimalBelow) + separator + bigger.suffix
            }
            return human(scaled, decimalBelow: decimalBelow) + separator + unit.suffix
        }
        return "0"
    }

    private static func human(_ value: Double, decimalBelow: Double = 10) -> String {
        value < decimalBelow
            ? String(format: "%.1f", value)
            : String(format: "%.0f", value)
    }
}

struct CounterSample: Equatable {
    var timestamp: TimeInterval
    var down: UInt64
    var up: UInt64
}

struct RateCalculator {
    private var previous: CounterSample?

    mutating func sample(at timestamp: TimeInterval, down: UInt64, up: UInt64) -> (down: Double, up: Double) {
        let current = CounterSample(timestamp: timestamp, down: down, up: up)
        defer { previous = current }

        guard let last = previous else { return (0, 0) }
        let elapsed = timestamp - last.timestamp
        guard elapsed > 0 else { return (0, 0) }

        let downDelta = down >= last.down ? Double(down - last.down) : 0
        let upDelta = up >= last.up ? Double(up - last.up) : 0
        return (downDelta / elapsed, upDelta / elapsed)
    }
}

struct UsageTotals: Codable, Equatable {
    var down: UInt64 = 0
    var up: UInt64 = 0
    var total: UInt64 { down + up }
}

func usageDayKey(_ date: Date, calendar: Calendar = .current) -> String {
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
}

func usageMonthKey(_ date: Date, calendar: Calendar = .current) -> String {
    let parts = calendar.dateComponents([.year, .month], from: date)
    return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
}

struct UsageAccumulator: Equatable {
    private(set) var days: [String: UsageTotals] = [:]
    // Per-interface breakdown (interface name -> day key -> totals). The
    // primary-interface `days` totals stay the single counted usage; this is
    // extra detail for the history view and CSV export.
    private(set) var perInterface: [String: [String: UsageTotals]] = [:]
    private(set) var session = UsageTotals()

    mutating func add(down: UInt64, up: UInt64, at date: Date, calendar: Calendar = .current) {
        let key = usageDayKey(date, calendar: calendar)
        var totals = days[key] ?? UsageTotals()
        totals.down += down
        totals.up += up
        days[key] = totals
        session.down += down
        session.up += up
    }

    mutating func addInterface(name: String, down: UInt64, up: UInt64, at date: Date, calendar: Calendar = .current) {
        let key = usageDayKey(date, calendar: calendar)
        var byDay = perInterface[name] ?? [:]
        var totals = byDay[key] ?? UsageTotals()
        totals.down += down
        totals.up += up
        byDay[key] = totals
        perInterface[name] = byDay
    }

    func totals(on date: Date, calendar: Calendar = .current) -> UsageTotals {
        days[usageDayKey(date, calendar: calendar)] ?? UsageTotals()
    }

    func interfaceTotals(name: String, on date: Date, calendar: Calendar = .current) -> UsageTotals {
        perInterface[name]?[usageDayKey(date, calendar: calendar)] ?? UsageTotals()
    }

    func interfaceNames() -> [String] {
        perInterface.keys.sorted()
    }

    func monthTotals(containing date: Date, calendar: Calendar = .current) -> UsageTotals {
        let prefix = usageMonthKey(date, calendar: calendar)
        return days.reduce(into: UsageTotals()) { result, entry in
            guard entry.key.hasPrefix(prefix) else { return }
            result.down += entry.value.down
            result.up += entry.value.up
        }
    }

    /// Drops per-interface day entries older than `days` so the JSON file
    /// stays small. Day keys are zero-padded ISO dates, so string comparison
    /// is chronological.
    mutating func pruneInterfaceHistory(keepingDays days: Int = 90, now: Date = Date(), calendar: Calendar = .current) {
        let cutoffDate = calendar.date(byAdding: .day, value: -days, to: now) ?? now
        let cutoff = usageDayKey(cutoffDate, calendar: calendar)
        for (name, byDay) in perInterface {
            let kept = byDay.filter { $0.key >= cutoff }
            if kept.isEmpty {
                perInterface.removeValue(forKey: name)
            } else {
                perInterface[name] = kept
            }
        }
    }

    mutating func restore(days: [String: UsageTotals], perInterface: [String: [String: UsageTotals]] = [:]) {
        self.days = days
        self.perInterface = perInterface
    }

    mutating func resetAll() {
        days.removeAll()
        perInterface.removeAll()
        session = UsageTotals()
    }
}

struct AlertLimits: Equatable {
    var dailyBytes: UInt64?
    var monthlyBytes: UInt64?
}

enum AlertKind: Hashable {
    case daily
    case monthly
}

/// Tracks which limits have already fired so an alert is delivered once per
/// day/month, not on every tick.
struct AlertState: Equatable {
    private(set) var alertedDay: String?
    private(set) var alertedMonth: String?

    init(alertedDay: String? = nil, alertedMonth: String? = nil) {
        self.alertedDay = alertedDay
        self.alertedMonth = alertedMonth
    }

    func due(today: UsageTotals, month: UsageTotals, limits: AlertLimits, dayKey: String, monthKey: String) -> [AlertKind] {
        var kinds: [AlertKind] = []
        if let limit = limits.dailyBytes, limit > 0, today.total >= limit, alertedDay != dayKey {
            kinds.append(.daily)
        }
        if let limit = limits.monthlyBytes, limit > 0, month.total >= limit, alertedMonth != monthKey {
            kinds.append(.monthly)
        }
        return kinds
    }

    mutating func mark(_ kind: AlertKind, dayKey: String, monthKey: String) {
        switch kind {
        case .daily: alertedDay = dayKey
        case .monthly: alertedMonth = monthKey
        }
    }

    mutating func reset() {
        alertedDay = nil
        alertedMonth = nil
    }
}

struct AlertSettings: Codable, Equatable {
    var enabled = false
    var dailyGB: Double?
    var monthlyGB: Double?
    var alertedDay: String?
    var alertedMonth: String?

    var limits: AlertLimits {
        AlertLimits(
            dailyBytes: dailyGB.map { UInt64(max(0, $0) * 1_000_000_000) },
            monthlyBytes: monthlyGB.map { UInt64(max(0, $0) * 1_000_000_000) }
        )
    }

    var state: AlertState {
        AlertState(alertedDay: alertedDay, alertedMonth: alertedMonth)
    }
}

struct StoredUsage {
    var days: [String: UsageTotals]
    var perInterface: [String: [String: UsageTotals]]
    var alerts: AlertSettings
}

struct UsageStore {
    private struct Payload: Codable {
        var version = 2
        var days: [String: UsageTotals]
        var perInterface: [String: [String: UsageTotals]]?
        var alerts: AlertSettings?
    }

    let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func load() -> StoredUsage {
        guard let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return StoredUsage(days: [:], perInterface: [:], alerts: AlertSettings())
        }
        return StoredUsage(
            days: payload.days,
            perInterface: payload.perInterface ?? [:],
            alerts: payload.alerts ?? AlertSettings()
        )
    }

    func save(_ usage: StoredUsage) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let payload = Payload(days: usage.days, perInterface: usage.perInterface, alerts: usage.alerts)
        let data = try JSONEncoder().encode(payload)
        try data.write(to: fileURL, options: .atomic)
    }
}

struct DayUsage: Identifiable, Equatable {
    var id: String { day }
    let day: String
    let date: Date
    let totals: UsageTotals
}

/// The most recent `limit` days of totals, oldest first, ready for charts.
func usageHistory(days: [String: UsageTotals], limit: Int = 30, calendar: Calendar = .current) -> [DayUsage] {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    // Day keys are produced with the same calendar (Persian on this system),
    // so parsing must use it too or the chart dates land centuries off.
    formatter.calendar = calendar
    formatter.timeZone = calendar.timeZone
    formatter.dateFormat = "yyyy-MM-dd"
    return days.keys.sorted().suffix(limit).compactMap { key in
        guard let date = formatter.date(from: key) else { return nil }
        return DayUsage(day: key, date: date, totals: days[key] ?? UsageTotals())
    }
}

func usageCSV(days: [String: UsageTotals], perInterface: [String: [String: UsageTotals]]) -> String {
    var lines = ["date,interface,down_bytes,up_bytes,total_bytes"]
    for date in days.keys.sorted() {
        let totals = days[date] ?? UsageTotals()
        lines.append("\(date),total,\(totals.down),\(totals.up),\(totals.total)")
    }
    for name in perInterface.keys.sorted() {
        let byDay = perInterface[name] ?? [:]
        for date in byDay.keys.sorted() {
            let totals = byDay[date] ?? UsageTotals()
            lines.append("\(date),\(name),\(totals.down),\(totals.up),\(totals.total)")
        }
    }
    return lines.joined(separator: "\n") + "\n"
}

func counterDelta(current: UInt64, previous: UInt64) -> UInt64 {
    current >= previous ? current - previous : 0
}

struct WidgetSnapshot: Codable, Equatable {
    var timestamp: TimeInterval
    var down: Double
    var up: Double
    var today: UsageTotals
    var month: UsageTotals
    var label: String
    var isOnline: Bool
}

struct WidgetSnapshotStore {
    let fileURL: URL

    // Inside the sandboxed widget FileManager homes point at the container, so the
    // real user folder comes from the password database instead.
    static var defaultURL: URL {
        let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Application Support/Flow/widget.json")
    }

    func load() -> WidgetSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(WidgetSnapshot.self, from: data)
    }

    func save(_ snapshot: WidgetSnapshot) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: fileURL, options: .atomic)
    }
}
