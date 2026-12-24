import AppKit
import Combine
import Foundation
import ServiceManagement
import UserNotifications
import WidgetKit

struct TrafficPoint: Identifiable {
    let id = UUID()
    let timestamp: Date
    let down: Double
    let up: Double
}

struct InterfaceReading: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let label: String
    let down: Double
    let up: Double
    let isPrimary: Bool
}

final class FlowModel: ObservableObject {
    @Published private(set) var downRate: Double = 0
    @Published private(set) var upRate: Double = 0
    @Published private(set) var history: [TrafficPoint] = []
    @Published private(set) var today = UsageTotals()
    @Published private(set) var month = UsageTotals()
    @Published private(set) var session = UsageTotals()
    @Published private(set) var interfaces: [InterfaceReading] = []
    @Published private(set) var primaryLabel = "No connection"
    @Published private(set) var isOnline = false
    @Published private(set) var menuBarImage: NSImage?
    @Published var launchAtLogin = false
    @Published var alertsEnabled = false
    @Published var dailyLimitInput = ""
    @Published var monthlyLimitInput = ""

    private let sampler = NetworkSampler()
    private let store: UsageStore
    private let widgetStore: WidgetSnapshotStore
    private var usage = UsageAccumulator()
    private var calculators: [String: RateCalculator] = [:]
    private var lastPrimary: (name: String, down: UInt64, up: UInt64)?
    private var lastInterfaceCounters: [String: CounterSample] = [:]
    private var timer: DispatchSourceTimer?
    // True while the popover is open: sample every second. Idle sampling is
    // slower to save battery; the menu bar stays readable either way.
    private var isActive = false
    private var dirty = false
    private var lastSave = Date.distantPast
    private var lastWidgetSave = Date.distantPast
    private var lastWidgetReload = Date.distantPast
    private var alertState = AlertState()
    private let activityToken: NSObjectProtocol
    private var observers: [NSObjectProtocol] = []

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        store = UsageStore(fileURL: support.appendingPathComponent("Flow/usage.json"))
        widgetStore = WidgetSnapshotStore(fileURL: WidgetSnapshotStore.defaultURL)
        let stored = store.load()
        usage.restore(days: stored.days, perInterface: stored.perInterface)
        usage.pruneInterfaceHistory()
        alertsEnabled = stored.alerts.enabled
        dailyLimitInput = Self.gbText(stored.alerts.dailyGB)
        monthlyLimitInput = Self.gbText(stored.alerts.monthlyGB)
        alertState = stored.alerts.state
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: .background,
            reason: "Flow samples network counters continuously"
        )
        history = (0..<60).map {
            TrafficPoint(timestamp: Date().addingTimeInterval(Double($0) - 59), down: 0, up: 0)
        }
        refreshLoginItem()
        refreshUsage(now: Date())
        menuBarImage = makeMenuBarImage()
        start()
    }

    func tick() {
        let snapshot = sampler.snapshot()
        let now = Date()
        var seen = Set<String>()
        var readings: [InterfaceReading] = []

        for item in snapshot.interfaces where item.isUp {
            seen.insert(item.name)
            var calculator = calculators[item.name] ?? RateCalculator()
            let rate = calculator.sample(at: snapshot.timestamp, down: item.down, up: item.up)
            calculators[item.name] = calculator

            if let last = lastInterfaceCounters[item.name] {
                let downBytes = counterDelta(current: item.down, previous: last.down)
                let upBytes = counterDelta(current: item.up, previous: last.up)
                if downBytes > 0 || upBytes > 0 {
                    usage.addInterface(name: item.name, down: downBytes, up: upBytes, at: now)
                    dirty = true
                }
            }
            lastInterfaceCounters[item.name] = CounterSample(
                timestamp: snapshot.timestamp, down: item.down, up: item.up
            )

            let isPrimary = item.name == snapshot.primaryName
            if isPrimary || rate.down > 1 || rate.up > 1 {
                readings.append(InterfaceReading(
                    name: item.name,
                    label: sampler.displayName(for: item.name),
                    down: rate.down,
                    up: rate.up,
                    isPrimary: isPrimary
                ))
            }
        }
        calculators = calculators.filter { seen.contains($0.key) }
        lastInterfaceCounters = lastInterfaceCounters.filter { seen.contains($0.key) }

        readings.sort { first, second in
            if first.isPrimary != second.isPrimary { return first.isPrimary }
            return first.down + first.up > second.down + second.up
        }

        let primaryReading = readings.first { $0.isPrimary }
        let down = primaryReading?.down ?? 0
        let up = primaryReading?.up ?? 0
        downRate = down
        upRate = up
        history.append(TrafficPoint(timestamp: now, down: down, up: up))
        if history.count > 60 { history.removeFirst(history.count - 60) }

        interfaces = Array(readings.prefix(3))
        isOnline = snapshot.primaryName != nil
        primaryLabel = snapshot.primaryName.map { sampler.displayName(for: $0) } ?? "No connection"

        if let name = snapshot.primaryName, let last = lastPrimary, last.name == name {
            let downBytes = counterDelta(current: snapshot.primaryDown, previous: last.down)
            let upBytes = counterDelta(current: snapshot.primaryUp, previous: last.up)
            if downBytes > 0 || upBytes > 0 {
                usage.add(down: downBytes, up: upBytes, at: now)
                dirty = true
            }
        } else if let last = lastPrimary,
                  let old = snapshot.interfaces.first(where: { $0.name == last.name }) {
            // The primary switched (for example to a VPN): count the old
            // interface's traffic up to this tick so nothing is lost in the gap.
            let downBytes = counterDelta(current: old.down, previous: last.down)
            let upBytes = counterDelta(current: old.up, previous: last.up)
            if downBytes > 0 || upBytes > 0 {
                usage.add(down: downBytes, up: upBytes, at: now)
                dirty = true
            }
        }
        if let name = snapshot.primaryName {
            lastPrimary = (name, snapshot.primaryDown, snapshot.primaryUp)
        } else {
            lastPrimary = nil
        }

        refreshUsage(now: now)
        checkAlerts(now: now)
        updateMenuBarImage()
        publishWidgetSnapshot(now: now, force: false)

        if dirty, now.timeIntervalSince(lastSave) > 5 {
            saveUsage()
        }
    }

    func resetUsage() {
        usage.resetAll()
        alertState.reset()
        dirty = true
        saveUsage()
        refreshUsage(now: Date())
        publishWidgetSnapshot(now: Date(), force: true)
    }

    func flush() {
        if dirty { saveUsage() }
        publishWidgetSnapshot(now: Date(), force: true)
    }

    func refreshLoginItem() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("Flow: launch-at-login failed: \(error.localizedDescription)")
        }
        refreshLoginItem()
    }

    func quit() {
        NSApplication.shared.terminate(nil)
    }

    // MARK: - Alerts

    func setAlertsEnabled(_ enabled: Bool) {
        alertsEnabled = enabled
        if enabled {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        persistAlertSettings()
    }

    func updateAlertLimits() {
        persistAlertSettings()
    }

    private func persistAlertSettings() {
        dirty = true
        saveUsage()
    }

    private func currentAlertSettings() -> AlertSettings {
        AlertSettings(
            enabled: alertsEnabled,
            dailyGB: parseGB(dailyLimitInput),
            monthlyGB: parseGB(monthlyLimitInput),
            alertedDay: alertState.alertedDay,
            alertedMonth: alertState.alertedMonth
        )
    }

    private func parseGB(_ text: String) -> Double? {
        let cleaned = text.replacingOccurrences(of: "،", with: ".").replacingOccurrences(of: ",", with: ".")
        guard let value = Double(cleaned), value > 0 else { return nil }
        return value
    }

    private func checkAlerts(now: Date) {
        guard alertsEnabled else { return }
        let dayKey = usageDayKey(now)
        let monthKey = usageMonthKey(now)
        let limits = currentAlertSettings().limits
        let kinds = alertState.due(today: today, month: month, limits: limits, dayKey: dayKey, monthKey: monthKey)
        for kind in kinds {
            alertState.mark(kind, dayKey: dayKey, monthKey: monthKey)
            postAlert(kind)
        }
    }

    private func postAlert(_ kind: AlertKind) {
        let content = UNMutableNotificationContent()
        switch kind {
        case .daily:
            content.title = "Flow: daily limit reached"
            content.body = "Today's usage is \(ByteFormat.bytes(Double(today.total)))."
        case .monthly:
            content.title = "Flow: monthly limit reached"
            content.body = "Usage this month is \(ByteFormat.bytes(Double(month.total)))."
        }
        let identifier = "flow.alert.\(kind).\(Int(Date().timeIntervalSince1970))"
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
        persistAlertSettings()
    }

    private static func gbText(_ value: Double?) -> String {
        guard let value, value > 0 else { return "" }
        return value == value.rounded() ? String(Int(value)) : String(format: "%g", value)
    }

    // MARK: - History

    func recentDays(limit: Int = 30) -> [DayUsage] {
        usageHistory(days: usage.days, limit: limit)
    }

    func interfaceTodayTotal(name: String) -> UsageTotals {
        usage.interfaceTotals(name: name, on: Date())
    }

    func exportCSV(to url: URL) throws {
        try usageCSV(days: usage.days, perInterface: usage.perInterface)
            .write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Timer

    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        rescheduleTimer()
    }

    private func start() {
        rescheduleTimer(initialDelay: 0.2)

        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.flush() })
        observers.append(center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.lastPrimary = nil
        })
    }

    private func rescheduleTimer(initialDelay: TimeInterval? = nil) {
        timer?.cancel()
        let newTimer = DispatchSource.makeTimerSource(queue: .main)
        let interval: TimeInterval = isActive ? 1.0 : 3.0
        let deadline = DispatchTime.now() + (initialDelay ?? interval)
        newTimer.schedule(
            deadline: deadline,
            repeating: interval,
            leeway: .milliseconds(150)
        )
        newTimer.setEventHandler { [weak self] in self?.tick() }
        newTimer.resume()
        timer = newTimer
    }

    private func refreshUsage(now: Date) {
        today = usage.totals(on: now)
        month = usage.monthTotals(containing: now)
        session = usage.session
    }

    // MARK: - Menu bar

    /// Two stacked lines — upload on top, download below — drawn as a
    /// template image so the system tints it for light/dark menu bars and
    /// the item stays as narrow as the wider of the two lines.
    private func makeMenuBarImage() -> NSImage {
        let upText = "↑ \(ByteFormat.compactRate(upRate))"
        let downText = "↓ \(ByteFormat.compactRate(downRate))"
        let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black,
        ]
        let textWidth = max(
            (upText as NSString).size(withAttributes: attrs).width,
            (downText as NSString).size(withAttributes: attrs).width
        )
        let width = ceil(textWidth) + 8
        let height: CGFloat = 24
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            let x = (rect.width - textWidth) / 2
            (upText as NSString).draw(at: NSPoint(x: x, y: 12), withAttributes: attrs)
            (downText as NSString).draw(at: NSPoint(x: x, y: 0), withAttributes: attrs)
            return true
        }
        image.isTemplate = true
        return image
    }

    private func updateMenuBarImage() {
        menuBarImage = makeMenuBarImage()
    }

    private func publishWidgetSnapshot(now: Date, force: Bool) {
        guard force || now.timeIntervalSince(lastWidgetSave) >= 5 else { return }
        let snapshot = WidgetSnapshot(
            timestamp: now.timeIntervalSince1970,
            down: downRate,
            up: upRate,
            today: today,
            month: month,
            label: primaryLabel,
            isOnline: isOnline
        )
        do {
            try widgetStore.save(snapshot)
            lastWidgetSave = now
        } catch {
            NSLog("Flow: could not save widget snapshot: \(error.localizedDescription)")
            return
        }
        if force || now.timeIntervalSince(lastWidgetReload) >= 60 {
            WidgetCenter.shared.reloadAllTimelines()
            lastWidgetReload = now
        }
    }

    private func saveUsage() {
        do {
            try store.save(StoredUsage(
                days: usage.days,
                perInterface: usage.perInterface,
                alerts: currentAlertSettings()
            ))
            dirty = false
            lastSave = Date()
        } catch {
            NSLog("Flow: could not save usage: \(error.localizedDescription)")
        }
    }
}
