import Foundation

var failures = 0
var checks = 0

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ name: String, file: StaticString = #file, line: UInt = #line) {
    checks += 1
    if actual != expected {
        failures += 1
        print("FAIL \(name): expected \(expected), got \(actual)  (\(file):\(line))")
    }
}

func expectTrue(_ condition: Bool, _ name: String, file: StaticString = #file, line: UInt = #line) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL \(name)  (\(file):\(line))")
    }
}

// MARK: - ByteFormat

expectEqual(ByteFormat.compactRate(0), "0", "compact zero")
expectEqual(ByteFormat.compactRate(-50), "0", "compact negative clamps to zero")
expectEqual(ByteFormat.compactRate(999), "999B", "compact bytes")
expectEqual(ByteFormat.compactRate(1_000), "1.0K", "compact kilobyte")
expectEqual(ByteFormat.compactRate(1_500), "1.5K", "compact one decimal below ten")
expectEqual(ByteFormat.compactRate(24_000), "24K", "compact whole number above ten")
expectEqual(ByteFormat.compactRate(999_999), "1.0M", "compact rounds up across unit")
expectEqual(ByteFormat.compactRate(1_500_000), "1.5M", "compact megabyte")
expectEqual(ByteFormat.compactRate(24_000_000), "24M", "compact whole megabytes")
expectEqual(ByteFormat.compactRate(1_500_000_000), "1.5G", "compact gigabyte")

expectEqual(ByteFormat.rate(0), "0 B/s", "rate zero")
expectEqual(ByteFormat.rate(999), "999 B/s", "rate bytes")
expectEqual(ByteFormat.rate(1_500), "1.5 KB/s", "rate kilobytes")
expectEqual(ByteFormat.rate(24_000_000), "24 MB/s", "rate megabytes")
expectEqual(ByteFormat.rate(999_999), "1.0 MB/s", "rate rounds across unit")

expectEqual(ByteFormat.bytes(0), "0 B", "total zero")
expectEqual(ByteFormat.bytes(999), "999 B", "total bytes")
expectEqual(ByteFormat.bytes(1_500), "1.5 KB", "total kilobytes")
expectEqual(ByteFormat.bytes(340_000_000), "340 MB", "total megabytes")
expectEqual(ByteFormat.bytes(12_400_000_000), "12.4 GB", "total gigabytes")

// MARK: - RateCalculator

var calculator = RateCalculator()
var rates = calculator.sample(at: 0, down: 1_000, up: 500)
expectEqual(rates.down, 0, "first sample has no download rate")
expectEqual(rates.up, 0, "first sample has no upload rate")

rates = calculator.sample(at: 1, down: 1_001_000, up: 50_500)
expectEqual(rates.down, 1_000_000, "download rate over one second")
expectEqual(rates.up, 50_000, "upload rate over one second")

rates = calculator.sample(at: 1.5, down: 1_501_000, up: 50_550)
expectEqual(rates.down, 1_000_000, "download rate over half a second")
expectEqual(rates.up, 100, "upload rate over half a second")

var clockJump = RateCalculator()
_ = clockJump.sample(at: 10, down: 0, up: 0)
rates = clockJump.sample(at: 10, down: 500, up: 500)
expectEqual(rates.down, 0, "zero elapsed returns zero download")
expectEqual(rates.up, 0, "zero elapsed returns zero upload")
rates = clockJump.sample(at: 11, down: 600, up: 700)
expectEqual(rates.down, 100, "zero elapsed sample becomes new baseline")
expectEqual(rates.up, 200, "zero elapsed sample rebaselines upload")

var reset = RateCalculator()
_ = reset.sample(at: 0, down: 1_000_000, up: 1_000_000)
rates = reset.sample(at: 1, down: 500_000, up: 1_200_000)
expectEqual(rates.down, 0, "decreasing counter is treated as reset")
expectEqual(rates.up, 200_000, "other direction still measured on reset")
rates = reset.sample(at: 2, down: 700_000, up: 1_300_000)
expectEqual(rates.down, 200_000, "download measured from post-reset baseline")
expectEqual(rates.up, 100_000, "upload continues after reset")

var backwards = RateCalculator()
_ = backwards.sample(at: 10, down: 0, up: 0)
rates = backwards.sample(at: 9, down: 100, up: 100)
expectEqual(rates.down, 0, "backwards clock returns zero")
rates = backwards.sample(at: 10, down: 300, up: 400)
expectEqual(rates.down, 200, "backwards clock rebaselines download")
expectEqual(rates.up, 300, "backwards clock rebaselines upload")

// MARK: - UsageAccumulator

var utc = Calendar(identifier: .gregorian)
utc.timeZone = TimeZone(secondsFromGMT: 0)!

func makeDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12, _ minute: Int = 0) -> Date {
    var components = DateComponents()
    components.year = year
    components.month = month
    components.day = day
    components.hour = hour
    components.minute = minute
    return utc.date(from: components)!
}

let october27 = makeDate(2026, 10, 27)
let october26 = makeDate(2026, 10, 26)
let november1 = makeDate(2026, 11, 1)

var usage = UsageAccumulator()
usage.add(down: 1_000, up: 200, at: october27, calendar: utc)
expectEqual(usage.totals(on: october27, calendar: utc), UsageTotals(down: 1_000, up: 200), "today totals")
expectEqual(usage.session, UsageTotals(down: 1_000, up: 200), "session totals")

usage.add(down: 500, up: 50, at: october27, calendar: utc)
usage.add(down: 2_000, up: 300, at: october26, calendar: utc)
usage.add(down: 7_000, up: 900, at: november1, calendar: utc)

expectEqual(usage.totals(on: october27, calendar: utc), UsageTotals(down: 1_500, up: 250), "same day accumulates")
expectEqual(usage.totals(on: october26, calendar: utc), UsageTotals(down: 2_000, up: 300), "other day separate")
expectEqual(usage.monthTotals(containing: october27, calendar: utc), UsageTotals(down: 3_500, up: 550), "month sums its days")
expectEqual(usage.monthTotals(containing: november1, calendar: utc), UsageTotals(down: 7_000, up: 900), "next month excludes october")
expectEqual(usage.session, UsageTotals(down: 10_500, up: 1_450), "session spans days")

let monthBoundary = makeDate(2026, 10, 31, 23, 59)
let nextMonth = makeDate(2026, 11, 1, 0, 1)
var boundaryUsage = UsageAccumulator()
boundaryUsage.add(down: 10, up: 1, at: monthBoundary, calendar: utc)
boundaryUsage.add(down: 20, up: 2, at: nextMonth, calendar: utc)
expectEqual(boundaryUsage.monthTotals(containing: monthBoundary, calendar: utc), UsageTotals(down: 10, up: 1), "late night stays in its month")
expectEqual(boundaryUsage.monthTotals(containing: nextMonth, calendar: utc), UsageTotals(down: 20, up: 2), "after midnight moves to next month")

usage.resetAll()
expectEqual(usage.totals(on: october27, calendar: utc), UsageTotals(), "reset clears days")
expectEqual(usage.session, UsageTotals(), "reset clears session")

var restored = UsageAccumulator()
restored.restore(days: ["2026-10-27": UsageTotals(down: 4_000, up: 500)])
expectEqual(restored.totals(on: october27, calendar: utc), UsageTotals(down: 4_000, up: 500), "restored day totals")
expectEqual(restored.session, UsageTotals(), "restore does not invent a session")

// MARK: - UsageStore

let temporaryRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("flow-tests-\(UUID().uuidString)", isDirectory: true)
let store = UsageStore(fileURL: temporaryRoot.appendingPathComponent("nested/usage.json"))

expectEqual(store.load().days, [:], "missing file loads empty usage")
expectEqual(store.load().perInterface, [:], "missing file loads empty per-interface usage")
expectTrue(!store.load().alerts.enabled, "missing file loads alerts disabled")

let savedDays = ["2026-10-27": UsageTotals(down: 12_345, up: 678), "2026-10-26": UsageTotals(down: 99, up: 1)]
let savedPerInterface = ["en0": ["2026-10-27": UsageTotals(down: 12_345, up: 678)]]
let savedAlerts = AlertSettings(enabled: true, dailyGB: 10, monthlyGB: 100, alertedDay: "2026-10-27", alertedMonth: nil)
try store.save(StoredUsage(days: savedDays, perInterface: savedPerInterface, alerts: savedAlerts))
expectEqual(store.load().days, savedDays, "usage survives save and load")
expectEqual(store.load().perInterface, savedPerInterface, "per-interface usage survives save and load")
expectEqual(store.load().alerts, savedAlerts, "alert settings survive save and load")

// A version-1 file (days only) must still load.
let legacyPayload = #"{"version":1,"days":{"2026-10-27":{"down":5,"up":2}}}"#
try legacyPayload.write(to: store.fileURL, atomically: true, encoding: .utf8)
expectEqual(store.load().days, ["2026-10-27": UsageTotals(down: 5, up: 2)], "legacy version-1 file loads")
expectEqual(store.load().perInterface, [:], "legacy file has no per-interface data")
expectTrue(!store.load().alerts.enabled, "legacy file has alerts disabled")

try "not json at all".write(to: store.fileURL, atomically: true, encoding: .utf8)
expectEqual(store.load().days, [:], "corrupt file loads empty usage")

try? FileManager.default.removeItem(at: temporaryRoot)

// MARK: - Per-interface accounting

var interfaceUsage = UsageAccumulator()
interfaceUsage.addInterface(name: "en0", down: 1_000, up: 200, at: october27, calendar: utc)
interfaceUsage.addInterface(name: "en0", down: 500, up: 50, at: october27, calendar: utc)
interfaceUsage.addInterface(name: "utun3", down: 700, up: 70, at: october27, calendar: utc)
expectEqual(
    interfaceUsage.interfaceTotals(name: "en0", on: october27, calendar: utc),
    UsageTotals(down: 1_500, up: 250),
    "interface totals accumulate"
)
expectEqual(
    interfaceUsage.interfaceTotals(name: "utun3", on: october27, calendar: utc),
    UsageTotals(down: 700, up: 70),
    "separate interfaces stay separate"
)
expectEqual(interfaceUsage.interfaceNames(), ["en0", "utun3"], "interface names sorted")
expectEqual(interfaceUsage.days, [:], "per-interface data does not touch day totals")

let oldDay = makeDate(2026, 1, 15)
interfaceUsage.addInterface(name: "en0", down: 10, up: 1, at: oldDay, calendar: utc)
interfaceUsage.pruneInterfaceHistory(keepingDays: 90, now: october27, calendar: utc)
expectEqual(
    interfaceUsage.perInterface["en0"]?.keys.sorted(),
    ["2026-10-27"],
    "prune keeps only recent interface days"
)

// MARK: - Alerts

var alerts = AlertState()
let alertLimits = AlertLimits(dailyBytes: 1_000, monthlyBytes: 10_000)
expectTrue(
    alerts.due(today: UsageTotals(down: 500), month: UsageTotals(), limits: alertLimits, dayKey: "2026-10-27", monthKey: "2026-10").isEmpty,
    "below limits raises no alert"
)
let dailyHit = alerts.due(today: UsageTotals(down: 1_000), month: UsageTotals(), limits: alertLimits, dayKey: "2026-10-27", monthKey: "2026-10")
expectEqual(dailyHit, [.daily], "daily limit fires once at the threshold")
alerts.mark(.daily, dayKey: "2026-10-27", monthKey: "2026-10")
expectTrue(
    alerts.due(today: UsageTotals(down: 5_000), month: UsageTotals(), limits: alertLimits, dayKey: "2026-10-27", monthKey: "2026-10").isEmpty,
    "same day does not fire twice"
)
let nextDayHit = alerts.due(today: UsageTotals(down: 1_000), month: UsageTotals(), limits: alertLimits, dayKey: "2026-10-28", monthKey: "2026-10")
expectEqual(nextDayHit, [.daily], "new day fires again")
alerts.mark(.daily, dayKey: "2026-10-28", monthKey: "2026-10")
let monthlyHit = alerts.due(today: UsageTotals(), month: UsageTotals(up: 10_000), limits: alertLimits, dayKey: "2026-10-28", monthKey: "2026-10")
expectEqual(monthlyHit, [.monthly], "monthly limit fires independently")
alerts.reset()
expectEqual(
    alerts.due(today: UsageTotals(down: 1_000), month: UsageTotals(up: 10_000), limits: alertLimits, dayKey: "2026-10-28", monthKey: "2026-10"),
    [.daily, .monthly],
    "reset clears fired alerts"
)
expectTrue(
    alerts.due(today: UsageTotals(down: 1_000), month: UsageTotals(), limits: AlertLimits(dailyBytes: 0), dayKey: "2026-10-28", monthKey: "2026-10").isEmpty,
    "zero limit never fires"
)
expectEqual(AlertSettings(enabled: true, dailyGB: 2.5, monthlyGB: nil).limits.dailyBytes, 2_500_000_000, "GB converts to bytes")

// MARK: - History and CSV

let historyDays = usageHistory(
    days: [
        "2026-10-25": UsageTotals(down: 10, up: 5),
        "2026-10-26": UsageTotals(down: 20, up: 5),
        "2026-10-27": UsageTotals(down: 30, up: 10),
        "2026-11-01": UsageTotals(down: 40, up: 10),
    ],
    limit: 3,
    calendar: utc
)
expectEqual(historyDays.map(\.day), ["2026-10-26", "2026-10-27", "2026-11-01"], "history keeps the newest days sorted")
expectEqual(historyDays.first?.totals.total, 25, "history carries totals")

let csv = usageCSV(
    days: ["2026-10-27": UsageTotals(down: 100, up: 40)],
    perInterface: ["en0": ["2026-10-27": UsageTotals(down: 100, up: 40)]]
)
expectEqual(
    csv,
    """
    date,interface,down_bytes,up_bytes,total_bytes
    2026-10-27,total,100,40,140
    2026-10-27,en0,100,40,140

    """,
    "CSV lists totals then per-interface rows"
)

// MARK: - WidgetSnapshot

let widgetRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("flow-widget-tests-\(UUID().uuidString)", isDirectory: true)
let widgetStore = WidgetSnapshotStore(fileURL: widgetRoot.appendingPathComponent("nested/widget.json"))

expectTrue(widgetStore.load() == nil, "missing widget snapshot loads nil")

let widgetSnapshot = WidgetSnapshot(
    timestamp: 1_700_000_000,
    down: 1_234_567,
    up: 89_012,
    today: UsageTotals(down: 4_000, up: 500),
    month: UsageTotals(down: 9_000, up: 1_500),
    label: "VPN",
    isOnline: true
)
try widgetStore.save(widgetSnapshot)
expectEqual(widgetStore.load(), widgetSnapshot, "widget snapshot survives save and load")

try "not json at all".write(to: widgetStore.fileURL, atomically: true, encoding: .utf8)
expectTrue(widgetStore.load() == nil, "corrupt widget snapshot loads nil")

try? FileManager.default.removeItem(at: widgetRoot)

expectTrue(
    WidgetSnapshotStore.defaultURL.path.hasSuffix("/Library/Application Support/Flow/widget.json"),
    "default widget snapshot sits in the real user support folder"
)
expectEqual(
    WidgetSnapshotStore.defaultURL.path,
    (String(cString: getpwuid(getuid()).pointee.pw_dir) as NSString)
        .appendingPathComponent("Library/Application Support/Flow/widget.json"),
    "default widget snapshot ignores the sandbox container home"
)

// MARK: - counterDelta

expectEqual(counterDelta(current: 100, previous: 40), 60, "counter delta grows")
expectEqual(counterDelta(current: 40, previous: 100), 0, "counter reset yields zero")
expectEqual(counterDelta(current: 0, previous: 0), 0, "counter delta zero")
expectEqual(counterDelta(current: UInt64.max, previous: 0), UInt64.max, "counter delta keeps full range")

// MARK: - Summary

if failures == 0 {
    print("PASS \(checks) checks")
    exit(0)
} else {
    print("FAILED \(failures) of \(checks) checks")
    exit(1)
}
