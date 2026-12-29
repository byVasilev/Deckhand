// Помощники: температура датчиков, «Не засыпать», предупреждения о долгой нагрузке.
import SwiftUI
import AppKit
import IOKit
import IOKit.pwr_mgt
@preconcurrency import UserNotifications

// MARK: - Температура (датчики Apple Silicon)
//
// macOS не даёт обычным программам официального способа читать датчики, поэтому используем
// внутренний интерфейс IOHIDEventSystem (так делают Stats, iStat и др.). Права администратора не нужны.
// Если после обновления macOS он перестанет работать, температура просто не будет показываться.

@MainActor
final class TempSensors: ObservableObject {
    static let shared = TempSensors()

    @Published private(set) var cpu: Double?       // самый горячий датчик кристалла процессора
    @Published private(set) var battery: Double?
    @Published private(set) var ssd: Double?
    @Published private(set) var history: [Double] = []   // CPU за последние ~5 минут

    private typealias ClientCreate = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias SetMatching = @convention(c) (AnyObject, CFDictionary) -> Int32
    private typealias CopyServices = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias CopyProp = @convention(c) (AnyObject, CFString) -> Unmanaged<AnyObject>?
    private typealias CopyEvent = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias GetFloat = @convention(c) (AnyObject, Int32) -> Double

    private var copyEvent: CopyEvent?
    private var getFloat: GetFloat?
    private var client: AnyObject?
    private var sensors: [(service: AnyObject, group: Group)] = []
    private enum Group { case cpu, battery, ssd }

    var available: Bool { cpu != nil }

    private init() { setUp() }

    private func setUp() {
        guard let h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let c = dlsym(h, "IOHIDEventSystemClientCreate"),
              let m = dlsym(h, "IOHIDEventSystemClientSetMatching"),
              let s = dlsym(h, "IOHIDEventSystemClientCopyServices"),
              let p = dlsym(h, "IOHIDServiceClientCopyProperty"),
              let e = dlsym(h, "IOHIDServiceClientCopyEvent"),
              let f = dlsym(h, "IOHIDEventGetFloatValue") else { return }
        let create = unsafeBitCast(c, to: ClientCreate.self)
        let setMatching = unsafeBitCast(m, to: SetMatching.self)
        let copyServices = unsafeBitCast(s, to: CopyServices.self)
        let copyProp = unsafeBitCast(p, to: CopyProp.self)
        copyEvent = unsafeBitCast(e, to: CopyEvent.self)
        getFloat = unsafeBitCast(f, to: GetFloat.self)

        guard let cl = create(kCFAllocatorDefault)?.takeRetainedValue() else { return }
        client = cl
        // 0xff00 / 5 — датчики температуры
        _ = setMatching(cl, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        guard let list = copyServices(cl)?.takeRetainedValue() as? [AnyObject] else { return }
        for svc in list {
            let name = (copyProp(svc, "Product" as CFString)?.takeRetainedValue() as? String) ?? ""
            let n = name.lowercased()
            if n.contains("tdie") || n.contains("soc die") { sensors.append((svc, .cpu)) }
            else if n.contains("battery") { sensors.append((svc, .battery)) }
            else if n.contains("nand") { sensors.append((svc, .ssd)) }
        }
        refresh()
    }

    func refresh() {
        guard let copyEvent, let getFloat, !sensors.isEmpty else { return }
        var cpuMax: Double?, bat: [Double] = [], nand: [Double] = []
        for (svc, group) in sensors {
            guard let ev = copyEvent(svc, 15, 0, 0)?.takeRetainedValue() else { continue }   // 15 = температура
            let t = getFloat(ev, 15 << 16)
            guard t > 5, t < 130 else { continue }   // отключённые датчики отдают мусор (например, −21 °C)
            switch group {
            case .cpu: cpuMax = max(cpuMax ?? t, t)
            case .battery: bat.append(t)
            case .ssd: nand.append(t)
            }
        }
        cpu = cpuMax
        battery = bat.max()
        ssd = nand.max()
        if let c = cpuMax {
            history.append(c)
            if history.count > 50 { history.removeFirst(history.count - 50) }   // 50 × 6 с = 5 минут
        }
    }

    static func color(_ t: Double?) -> Color {
        guard let t else { return Theme.secondary }
        return t >= 85 ? Theme.red : t >= 65 ? Theme.amber : Theme.green
    }

    static func text(_ t: Double?) -> String { t.map { String(format: "%.0f°", $0) } ?? "—" }
}

/// Маленький график температуры процессора
struct TempSparkline: View {
    let values: [Double]
    var body: some View {
        GeometryReader { geo in
            if values.count > 1 {
                let lo = min(values.min() ?? 40, 40), hi = max(values.max() ?? 90, 90)
                let pts = values.enumerated().map { i, v in
                    CGPoint(x: geo.size.width * CGFloat(i) / CGFloat(values.count - 1),
                            y: geo.size.height * (1 - CGFloat((v - lo) / max(1, hi - lo))))
                }
                Path { p in p.addLines(pts) }
                    .stroke(TempSensors.color(values.last), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

// MARK: - «Не засыпать»

enum AwakeMode: Equatable { case off, timed, forever, claude }

@MainActor
final class KeepAwake: ObservableObject {
    static let shared = KeepAwake()

    @Published private(set) var mode: AwakeMode = .off
    @Published private(set) var until: Date?
    @Published private(set) var holding = false          // сейчас реально не даём уснуть
    @Published private(set) var claudeBusy = false
    @AppStorage("awakeDisplay") var keepDisplay = false { didSet { if holding { release(); hold() } } }

    private var assertionID: IOPMAssertionID = 0
    private var claudeLastActive: Date?
    /// Claude Code считается «работающим», пока был занят процессором в последние 10 минут
    static let claudeGrace: TimeInterval = 600

    var isOn: Bool { mode != .off }

    var status: String {
        switch mode {
        case .off: return "Выключено"
        case .forever: return "Пока не выключу"
        case .timed:
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            return until.map { "До \(f.string(from: $0))" } ?? "Включено"
        case .claude: return claudeBusy ? "Пока работает Claude Code: работает" : "Пока работает Claude Code: ждёт задачу"
        }
    }

    func start(minutes: Int) {
        mode = .timed
        until = Date().addingTimeInterval(TimeInterval(minutes * 60))
        hold()
        Toast.shared.show("Mac не уснёт \(minutes >= 60 ? "\(minutes / 60) ч" : "\(minutes) мин")")
    }

    func startForever() { mode = .forever; until = nil; hold(); Toast.shared.show("Mac не уснёт, пока не выключите") }

    func startWhileClaude() {
        mode = .claude
        until = nil
        claudeLastActive = Date()
        hold()
        Toast.shared.show("Mac не уснёт, пока работает Claude Code")
    }

    func stop() { mode = .off; until = nil; release() }

    /// Вызывается каждые 2 секунды с данными о программах
    func tick(apps: [AppUsage]) {
        switch mode {
        case .off, .forever: break
        case .timed:
            if let u = until, Date() >= u { stop(); Toast.shared.show("«Не засыпать» выключено: время вышло") }
        case .claude:
            // Claude Code в терминале и в приложении Claude работает процессами с именем «claude»
            let busy = apps.contains { $0.name.lowercased().hasPrefix("claude") && $0.name != "Claude" && $0.cpu > 2 }
            if claudeBusy != busy { claudeBusy = busy }
            if busy { claudeLastActive = Date() }
            let active = claudeLastActive.map { Date().timeIntervalSince($0) < Self.claudeGrace } ?? false
            if active && !holding { hold() }
            if !active && holding { release() }
        }
    }

    private func hold() {
        guard !holding else { return }
        let type = (keepDisplay ? kIOPMAssertionTypePreventUserIdleDisplaySleep : kIOPMAssertionTypePreventUserIdleSystemSleep) as CFString
        if IOPMAssertionCreateWithName(type, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                       "Deckhand: «Не засыпать»" as CFString, &assertionID) == kIOReturnSuccess {
            holding = true
        }
    }

    private func release() {
        guard holding else { return }
        IOPMAssertionRelease(assertionID)
        holding = false
    }
}

struct AwakeMenu: View {
    @ObservedObject var awake = KeepAwake.shared
    var body: some View {
        Menu {
            Text(awake.isOn ? "Сейчас: \(awake.status)" : "Mac засыпает как обычно")
            Divider()
            Button("На 30 минут") { awake.start(minutes: 30) }
            Button("На 1 час") { awake.start(minutes: 60) }
            Button("На 2 часа") { awake.start(minutes: 120) }
            Button("Пока не выключу") { awake.startForever() }
            Button("Пока работает Claude Code") { awake.startWhileClaude() }
            Divider()
            Toggle("И не гасить экран", isOn: $awake.keepDisplay)
            if awake.isOn {
                Divider()
                Button("Выключить") { awake.stop() }
            }
        } label: {
            Image(systemName: awake.isOn ? "cup.and.saucer.fill" : "cup.and.saucer")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .tip(awake.isOn ? "Не засыпать: \(awake.status)" : "Не засыпать")
    }
}

// MARK: - Предупреждения о долгой нагрузке

@MainActor
final class LoadAlerts: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = LoadAlerts()

    @AppStorage("alertsOn") var enabled = true
    @AppStorage("alertThreshold") var threshold = 80     // % одного ядра
    @AppStorage("alertMinutes") var minutes = 5
    @AppStorage("alertSystem") var systemToo = true      // предупреждать и о системных процессах
    @Published private(set) var ignored: [String] = UserDefaults.standard.stringArray(forKey: "alertIgnore") ?? []

    weak var monitor: Monitor?
    private var since: [String: Date] = [:]
    private var lastNotified: [String: Date] = [:]
    private var setUpDone = false

    /// Сколько секунд программа без перерыва грузит процессор выше порога
    func sustained(_ id: String) -> TimeInterval? { since[id].map { Date().timeIntervalSince($0) } }

    private func setUp() {
        guard !setUpDone, Bundle.main.bundleIdentifier != nil else { return }
        setUpDone = true
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        let quit = UNNotificationAction(identifier: "quit", title: "Завершить…", options: [.foreground])
        let ignore = UNNotificationAction(identifier: "ignore", title: "Не следить за ней", options: [])
        let help = UNNotificationAction(identifier: "help", title: "Что делать", options: [.foreground])
        c.setNotificationCategories([
            UNNotificationCategory(identifier: "load", actions: [quit, ignore], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "loadSystem", actions: [help, ignore], intentIdentifiers: [], options: []),
        ])
    }

    /// Сколько минут подряд должна держаться нагрузка, чтобы предупредить
    private func requiredMinutes(_ a: AppUsage) -> Int {
        guard a.isSystem else { return minutes }
        // Системным процессам даём больше времени: короткие всплески у них нормальны
        return usuallyBusy.contains(a.name) ? max(minutes, 60) : max(minutes, 10)
    }

    /// kernel_task пропускаем: он «грузит» процессор, чтобы охладить Mac, это следствие, а не причина
    private func watched(_ a: AppUsage) -> Bool {
        a.isSystem ? (systemToo && a.name != "kernel_task" && !a.name.hasPrefix("kernel_task")) : a.canQuit
    }

    /// Возвращает программы, о которых пора предупредить (отдельно от показа, чтобы можно было проверить)
    func due(apps: [AppUsage], now: Date) -> [AppUsage] {
        let present = Set(apps.map(\.id))
        since = since.filter { present.contains($0.key) }
        for a in apps {
            if a.cpu >= Double(threshold) {
                since[a.id] = since[a.id] ?? now
            } else if a.cpu < Double(threshold) * 0.7 {
                since[a.id] = nil   // небольшие провалы ниже порога (80 → 75%) отсчёт не сбрасывают
            }
        }
        guard enabled else { return [] }
        return apps.filter { a in
            guard watched(a), !ignored.contains(a.id), let start = since[a.id],
                  now.timeIntervalSince(start) >= Double(requiredMinutes(a) * 60) else { return false }
            // О программах — не чаще раза в 30 мин, о системных процессах — раза в 3 часа
            if let last = lastNotified[a.id], now.timeIntervalSince(last) < (a.isSystem ? 10800 : 1800) { return false }
            lastNotified[a.id] = now
            return true
        }
    }

    func check(apps: [AppUsage]) {
        let now = Date()
        for a in due(apps: apps, now: now) { notify(a, for: now.timeIntervalSince(since[a.id] ?? now)) }
    }

    private func notify(_ app: AppUsage, for seconds: TimeInterval) {
        setUp()
        let c = UNUserNotificationCenter.current()
        c.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "«\(app.name)» грузит процессор"
            content.body = String(format: "Уже %d мин на %.0f%%. ", Int(seconds / 60), app.cpu)
                + (app.isSystem ? "Это системный процесс macOS. Нажмите, чтобы узнать, что делать."
                                : "Из-за этого Mac греется и быстрее разряжается.")
            content.sound = .default
            content.categoryIdentifier = app.isSystem ? "loadSystem" : "load"
            content.userInfo = ["id": app.id]
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "load-\(app.id)", content: content, trigger: nil))
        }
    }

    func ignore(_ id: String) {
        if !ignored.contains(id) { ignored.append(id) }
        UserDefaults.standard.set(ignored, forKey: "alertIgnore")
    }

    func clearIgnored() { ignored = []; UserDefaults.standard.set(ignored, forKey: "alertIgnore") }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["id"] as? String ?? ""
        let action = response.actionIdentifier
        Task { @MainActor in
            if action == "ignore" {
                self.ignore(id)
            } else if let app = self.monitor?.apps.first(where: { $0.id == id }) {
                if app.isSystem { showAdvice(app); completionHandler(); return }
                self.monitor?.confirmQuit(app)   // «Завершить…» или клик по уведомлению: спросим подтверждение
            }
            completionHandler()
        }
    }
}

struct SettingsMenu: View {
    @ObservedObject var alerts = LoadAlerts.shared
    @AppStorage("menuTemp") private var menuTemp = true
    var body: some View {
        Menu {
            Toggle("Температура в строке меню", isOn: $menuTemp)
            Divider()
            Toggle("Предупреждать о долгой нагрузке", isOn: $alerts.enabled)
            Toggle("…и о системных процессах", isOn: $alerts.systemToo).disabled(!alerts.enabled)
            Picker("Порог", selection: $alerts.threshold) {
                Text("50% ядра").tag(50); Text("80% ядра").tag(80); Text("100% ядра").tag(100); Text("200% (2 ядра)").tag(200)
            }
            Picker("Сколько длится", selection: $alerts.minutes) {
                Text("3 минуты").tag(3); Text("5 минут").tag(5); Text("10 минут").tag(10); Text("20 минут").tag(20)
            }
            if !alerts.ignored.isEmpty {
                Button("Снова следить за всеми (\(alerts.ignored.count))") { alerts.clearIgnored() }
            }
        } label: {
            Image(systemName: "gearshape")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .tip("Настройки")
    }
}
