// Deckhand — помощник в строке меню Mac: нагрузка и температура, скриншоты, полка, место на диске.
import SwiftUI
import AppKit
import Darwin

// MARK: - Сбор данных

struct ProcSample {
    let pid: pid_t
    let ppid: pid_t
    let rssKB: Int
    let cpuSeconds: Double
    let age: Double         // сколько секунд назад запущен
    let path: String
}

struct AppUsage: Identifiable {
    let id: String          // ключ группы
    let name: String
    let icon: NSImage?
    let cpu: Double         // % одного ядра (100% = одно ядро полностью)
    let memoryBytes: Int
    let processCount: Int
    let mainPID: pid_t
    let pids: [pid_t]
    let cpuTime: Double     // процессорное время с запуска, секунды (сумма по группе)
    let age: Double         // сколько работает самый старый процесс группы, секунды
    let isGUI: Bool
    let isSystem: Bool
    var canQuit: Bool { !isSystem && mainPID != getpid() }
}

enum Level {
    case low, high, critical
    init(cpu: Double) { self = cpu >= 80 ? .critical : cpu >= 30 ? .high : .low }
    var color: Color {
        switch self { case .low: return Theme.green; case .high: return Theme.amber; case .critical: return Theme.red }
    }
    var title: String {
        switch self { case .low: return "норма"; case .high: return "много"; case .critical: return "критично" }
    }
}

/// Системные процессы macOS не даём завершать.
private func isSystemPath(_ path: String) -> Bool {
    let prefixes = ["/System/", "/usr/", "/sbin/", "/bin/", "/Library/Apple/", "/private/", "kernel_task"]
    return path.isEmpty || prefixes.contains { path.hasPrefix($0) }
}

/// macOS умеет говорить, какая программа "ответственна" за процесс (так делает Мониторинг системы).
private typealias RespFn = @convention(c) (pid_t) -> pid_t
private let responsibleFn: RespFn? = {
    guard let h = dlopen(nil, RTLD_NOW),
          let s = dlsym(h, "responsibility_get_pid_responsible_for_pid") else { return nil }
    return unsafeBitCast(s, to: RespFn.self)
}()

private func responsiblePID(_ pid: pid_t) -> pid_t {
    guard let f = responsibleFn else { return pid }
    let r = f(pid)
    return r > 0 ? r : pid
}

/// Физическая память так, как её считает Мониторинг системы (phys_footprint). Доступна для процессов пользователя.
private func footprint(_ pid: pid_t) -> Int? {
    var info = rusage_info_v4()
    let ok = withUnsafeMutablePointer(to: &info) { p -> Int32 in
        p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
        }
    }
    return ok == 0 ? Int(info.ri_phys_footprint) : nil
}

private func parseCPUTime(_ s: Substring) -> Double {
    // форматы: "MM:SS.ss", "HH:MM:SS.ss", "D-HH:MM:SS"
    var total = 0.0, days = 0.0
    var str = String(s)
    if let dash = str.firstIndex(of: "-") {
        days = Double(str[..<dash]) ?? 0
        str = String(str[str.index(after: dash)...])
    }
    for part in str.split(separator: ":") {
        total = total * 60 + (Double(part) ?? 0)
    }
    return days * 86400 + total
}

private func readProcesses() -> [ProcSample] {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/ps")
    task.arguments = ["-axo", "pid=,ppid=,rss=,cputime=,etime=,comm="]
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    do { try task.run() } catch { return [] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    guard let text = String(data: data, encoding: .utf8) else { return [] }

    var result: [ProcSample] = []
    for line in text.split(separator: "\n") {
        let parts = line.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
        guard parts.count == 6, let pid = pid_t(parts[0]), let ppid = pid_t(parts[1]),
              let rss = Int(parts[2]) else { continue }
        result.append(ProcSample(pid: pid, ppid: ppid, rssKB: rss, cpuSeconds: parseCPUTime(parts[3]), age: parseCPUTime(parts[4]),
                                 path: String(parts[5]).trimmingCharacters(in: .whitespaces)))
    }
    return result
}

/// Имя группы по пути: первая ".app" в пути, иначе имя исполняемого файла.
private func groupInfo(forPath path: String) -> (key: String, name: String, bundlePath: String?) {
    if let r = path.range(of: ".app/") ?? (path.hasSuffix(".app") ? path.range(of: ".app") : nil) {
        let bundlePath = String(path[..<r.upperBound]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let full = bundlePath.hasPrefix("/") ? bundlePath : "/" + bundlePath
        let name = (full as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")
        return (full, name, full)
    }
    let name = (path as NSString).lastPathComponent
    return (path, name.isEmpty ? path : name, nil)
}

enum Heat: String {
    case nominal, fair, serious, critical
    init(_ s: ProcessInfo.ThermalState) {
        switch s {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .nominal
        }
    }
    var title: String {
        switch self {
        case .nominal: return "Температура в норме"
        case .fair: return "Тёплый"
        case .serious: return "Горячий: процессор замедляется"
        case .critical: return "Перегрев!"
        }
    }
    var color: Color {
        switch self {
        case .nominal: return Theme.green
        case .fair: return Theme.amber
        case .serious: return Theme.amber
        case .critical: return Theme.red
        }
    }
    var symbol: String {
        switch self {
        case .nominal: return "thermometer.low"
        case .fair: return "thermometer.medium"
        case .serious, .critical: return "thermometer.high"
        }
    }
}

@MainActor
final class Monitor: ObservableObject {
    @Published var apps: [AppUsage] = []
    @Published var heat: Heat = Heat(ProcessInfo.processInfo.thermalState)
    @Published var totalCPU: Double = 0
    @Published var usedMemory: Int = 0
    let totalMemory = Int(ProcessInfo.processInfo.physicalMemory)
    private var floatingStarted = false
    private var lastTemp = Date.distantPast
    private var refreshing = false
    let cores = ProcessInfo.processInfo.activeProcessorCount

    private var lastCPU: [pid_t: Double] = [:]
    private var lastTime: Date?
    private var timer: Timer?
    private let iconCache = NSCache<NSString, NSImage>()

    init() {
        refresh()
        schedule()
        MainPulse.shared.onOpen = { [weak self] in
            guard let self else { return }
            // Окно открыли: обновляем сразу (если данные не совсем свежие) и переходим на частый опрос
            if self.lastTime.map({ Date().timeIntervalSince($0) > 1 }) ?? true { self.refresh() }
            self.schedule()
        }
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.heat = Heat(ProcessInfo.processInfo.thermalState) }
        }
    }

    /// Каждый опрос — это запуск ps, поэтому часто опрашиваем, только пока открыто главное окно
    static let activeInterval: TimeInterval = 2, idleInterval: TimeInterval = 5

    private func schedule() {
        timer?.invalidate()
        let every = MainPulse.shared.visible ? Self.activeInterval : Self.idleInterval
        let t = Timer(timeInterval: every, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.refresh(); self?.schedule() }
        }
        t.tolerance = every * 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        Task.detached(priority: .utility) {
            let procs = readProcesses()
            let fps = procs.map { footprint($0.pid) }
            let resp = procs.map { responsiblePID($0.pid) }
            await MainActor.run { self.refreshing = false; self.aggregate(procs, fps, resp) }
        }
    }

    private func aggregate(_ procs: [ProcSample], _ fps: [Int?], _ resp: [pid_t]) {
        let now = Date()
        let dt = lastTime.map { now.timeIntervalSince($0) } ?? 0
        let pathByPID = Dictionary(procs.map { ($0.pid, $0.path) }, uniquingKeysWith: { a, _ in a })

        struct Acc { var name: String; var bundle: String?; var ownerPath: String; var cpu = 0.0; var time = 0.0; var age = 0.0; var mem = 0; var count = 0; var mainPID: pid_t; var pids: [pid_t] = [] }
        var groups: [String: Acc] = [:]
        var newCPU: [pid_t: Double] = [:]
        var total = 0.0

        for (i, p) in procs.enumerated() {
            newCPU[p.pid] = p.cpuSeconds
            var cpu = 0.0
            if dt > 0.5, let prev = lastCPU[p.pid] {
                cpu = max(0, (p.cpuSeconds - prev) / dt * 100)
            }
            total += cpu
            let mem = fps[i] ?? p.rssKB * 1024

            let owner = resp[i]
            let ownerPath = pathByPID[owner] ?? p.path
            var g = groupInfo(forPath: ownerPath)
            // Если владелец не .app, но сам процесс внутри .app — группируем по .app процесса
            if g.bundlePath == nil { let own = groupInfo(forPath: p.path); if own.bundlePath != nil { g = own } }
            // Процесс без полного пути (например, adb): подписываем, какая программа его запустила
            if g.bundlePath == nil, !p.path.hasPrefix("/"), p.ppid > 1, let pp = pathByPID[p.ppid] {
                let parent = groupInfo(forPath: pp)
                if parent.bundlePath != nil {
                    g = (g.key + "@" + parent.key, "\(g.name) (\(parent.name))", nil)
                }
            }
            if p.pid == 0 { g = ("kernel_task", "kernel_task (система)", nil) }
            let usedOwner = g.bundlePath == nil || ownerPath.hasPrefix(g.key)
            let mainPath = p.pid == 0 ? "kernel_task" : (usedOwner ? ownerPath : p.path)

            var acc = groups[g.key] ?? Acc(name: g.name, bundle: g.bundlePath, ownerPath: mainPath,
                                           mainPID: usedOwner ? owner : p.pid)
            if p.pid != owner, groups[g.key] == nil, !usedOwner { acc.mainPID = p.pid }
            acc.pids.append(p.pid)
            acc.cpu += cpu
            acc.time += p.cpuSeconds
            acc.age = max(acc.age, p.age)
            acc.mem += mem
            acc.count += 1
            groups[g.key] = acc
        }
        lastCPU = newCPU
        lastTime = now
        totalCPU = total
        usedMemory = Self.systemUsedMemory()

        let running = NSWorkspace.shared.runningApplications
        apps = groups.map { key, a in
            let runningApp = a.bundle.flatMap { b in running.first { $0.bundleURL?.path == b } }
            return AppUsage(id: key,
                            name: runningApp?.localizedName ?? a.name,
                            icon: icon(for: a.bundle, fallback: a.name),
                            cpu: a.cpu, memoryBytes: a.mem, processCount: a.count,
                            mainPID: runningApp?.processIdentifier ?? a.mainPID,
                            pids: a.pids, cpuTime: a.time, age: a.age,
                            isGUI: runningApp != nil,
                            isSystem: isSystemPath(a.bundle ?? a.ownerPath))
        }
        heat = Heat(ProcessInfo.processInfo.thermalState)
        if now.timeIntervalSince(lastTemp) > 4.4 { lastTemp = now; TempSensors.shared.refresh() }   // раз в 5–6 с
        LoadAlerts.shared.monitor = self
        LoadAlerts.shared.check(apps: apps)
        KeepAwake.shared.tick(apps: apps)
        let top = apps.max { $0.cpu < $1.cpu }.flatMap { $0.cpu >= 50 ? "\($0.name.prefix(12)) \(Int($0.cpu))%" : nil }
        MenuState.shared.update(.init(symbol: heat.symbol,
                                      temp: TempSensors.shared.available ? TempSensors.text(TempSensors.shared.cpu) : nil,
                                      top: top))
        MainPulse.shared.beat()
        if !floatingStarted && !CommandLine.arguments.contains("--dump") {
            floatingStarted = true
            FloatingController.shared.monitor = self
            if UserDefaults.standard.object(forKey: "floatingVisible") as? Bool ?? true {
                FloatingController.shared.show()
            }
        }
    }

    private func icon(for bundle: String?, fallback: String) -> NSImage? {
        guard let bundle else { return nil }
        if let c = iconCache.object(forKey: bundle as NSString) { return c }
        let img = NSWorkspace.shared.icon(forFile: bundle)
        img.size = NSSize(width: 18, height: 18)
        iconCache.setObject(img, forKey: bundle as NSString)
        return img
    }

    private static func systemUsedMemory() -> Int {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard r == KERN_SUCCESS else { return 0 }
        let page = Int(vm_kernel_page_size)
        // как "Использовано памяти" в Мониторинге: app + wired + compressed
        let app = Int(stats.internal_page_count) - Int(stats.purgeable_count)
        return (app + Int(stats.wire_count) + Int(stats.compressor_page_count)) * page
    }

    /// Мягко: как Cmd+Q у программы или обычный сигнал завершения для фонового процесса.
    func quit(_ app: AppUsage, force: Bool) {
        if app.isGUI, let ra = NSRunningApplication(processIdentifier: app.mainPID) {
            if force { ra.forceTerminate() } else { ra.terminate() }
        }
        if force || !app.isGUI {
            for pid in app.pids where pid > 1 && pid != getpid() { kill(pid, force ? SIGKILL : SIGTERM) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.refresh() }
    }

    func confirmQuit(_ app: AppUsage) {
        var info = String(format: "Сейчас: процессор %.0f%%, память %@.", app.cpu, formatBytes(app.memoryBytes))
        if app.processCount > 1 { info += " Процессов в группе: \(app.processCount)." }
        info += app.isGUI ? "\n\nНесохранённые данные в этой программе могут пропасть."
                          : "\n\nЭто фоновый процесс. Программа, которая его запустила, может перестать работать как надо."
        var icon: NSImage?
        if let i = app.icon { let big = i.copy() as! NSImage; big.size = NSSize(width: 64, height: 64); icon = big }
        ConfirmCenter.shared.ask("Завершить «\(app.name)»?", info, icon: icon, buttons: [
            ConfirmButton(title: "Завершить", role: .destructive) { self.quit(app, force: false) },
            ConfirmButton(title: "Завершить принудительно", role: .destructive) { self.quit(app, force: true) },
            ConfirmButton(title: "Отмена", role: .cancel),
        ])
    }
}

// MARK: - Пояснения к процессам

private let knownProcesses: [(match: String, text: String)] = [
    ("kernel_task", "Ядро macOS. Если оно «ест» много процессора, это часто значит, что Mac специально притормаживает себя, чтобы остыть. Это следствие нагрева, а не причина."),
    ("WindowServer", "Рисует всё, что на экране: окна, анимации, прозрачность, курсор. Нагрузка растёт от множества открытых окон, видео, внешнего монитора и живых обоев."),
    ("logd", "Системный журнал. Записывает сообщения от всех программ. Если грузит сильно, какая-то программа пишет слишком много сообщений."),
    ("legacyScreenSaver", "Заставка и живые (анимированные) обои. Может заметно грузить Mac, если стоят видеообои."),
    ("corespeechd", "Слушает фразу «Привет, Siri» и распознаёт речь."),
    ("mds", "Spotlight: индексирует файлы для поиска. После установки программ или копирования файлов может грузить Mac какое-то время."),
    ("mdworker", "Spotlight: читает файлы для индекса поиска. Обычно затихает сам."),
    ("corespotlightd", "Spotlight: индексирует содержимое программ (почта, заметки) для поиска."),
    ("coreaudiod", "Звук: воспроизведение, микрофон, наушники."),
    ("launchd", "Самый первый процесс macOS. Запускает и следит за всеми остальными."),
    ("launchservicesd", "Помнит, какие программы установлены и какой программой открывать какие файлы."),
    ("tccd", "Следит за разрешениями: доступ программ к камере, микрофону, файлам."),
    ("loginwindow", "Ваш сеанс входа в систему: экран входа, блокировка, выход."),
    ("Пункт управления", "Пункт управления в строке меню: Wi-Fi, звук, яркость."),
    ("ControlCenter", "Пункт управления в строке меню: Wi-Fi, звук, яркость."),
    ("AppleBCMWLAN", "Драйвер Wi-Fi."),
    ("airportd", "Управление Wi-Fi."),
    ("BTLEServer", "Служба Bluetooth LE: связь с мышью, клавиатурой, часами и другими устройствами. В норме почти не грузит процессор."),
    ("bluetoothd", "Bluetooth: наушники, мышь, клавиатура."),
    ("photoanalysisd", "Фото: распознаёт лица и предметы на снимках. Работает, когда Mac простаивает."),
    ("photolibraryd", "Фото: обслуживает медиатеку."),
    ("backupd", "Time Machine: резервное копирование."),
    ("cloudd", "iCloud: синхронизация данных."),
    ("bird", "iCloud Drive: синхронизация файлов."),
    ("fileproviderd", "Синхронизация облачных папок (iCloud Drive, Google Drive, Dropbox). Много работает, пока загружаются файлы. Часами без синхронизации — признак зависания."),
    ("nsurlsessiond", "Фоновые загрузки: обновления, iCloud, App Store."),
    ("softwareupdated", "Проверка и загрузка обновлений macOS."),
    ("syspolicyd", "Проверка безопасности программ перед запуском."),
    ("trustd", "Проверка сертификатов (безопасность сайтов и программ)."),
    ("XprotectService", "Встроенный антивирус macOS."),
    ("PerfPowerServices", "Учёт расхода энергии и батареи."),
    ("powerd", "Управление питанием и сном."),
    ("Dock", "Док, Launchpad и переключение рабочих столов."),
    ("Finder", "Finder: файлы, папки, рабочий стол."),
    ("SystemUIServer", "Значки в строке меню."),
    ("NotificationCenter", "Уведомления и виджеты."),
    ("WallpaperAgent", "Обои рабочего стола."),
    ("distnoted", "Передаёт системные сообщения между программами."),
    ("cfprefsd", "Хранит настройки программ."),
    ("adb", "Android Debug Bridge: связь с Android-эмулятором или телефоном. Иногда «зависает» в цикле и грузит процессор впустую. Обычно его можно смело завершить."),
    ("mediaanalysisd", "Фото: анализирует снимки и видео (лица, предметы, текст). Работает, когда Mac не занят, и затихает сам. Если греет Mac постоянно, откройте «Фото» и дайте ему закончить анализ на зарядке."),
    ("spotlightknowledged", "Spotlight и Siri: разбирают содержимое файлов и программ для умного поиска. Обычно затихает через несколько минут."),
    ("siriknowledged", "Siri: собирает подсказки из ваших программ."),
    ("swcd", "Связывает сайты с программами (общие пароли, ссылки на приложения)."),
    ("nehelper", "Сетевые расширения: VPN, фильтры трафика."),
    ("WindowManager", "Окна, Stage Manager, переключение рабочих столов."),
    ("mds_stores", "Spotlight: хранит индекс поиска."),
    ("claude", "Claude Code: ассистент в терминале или приложении Claude."),
    ("Deckhand", "Это приложение. Оно само почти ничего не потребляет."),
]

/// Что это за процесс, одной-двумя фразами
func systemSummary(_ app: AppUsage) -> String {
    let n = app.name
    let text: String
    if let k = knownProcesses.first(where: { n == $0.match || n.hasPrefix($0.match + " ") || n.hasPrefix($0.match + "_")
                                             || (n.contains(".") && n.hasSuffix($0.match)) }) {
        text = k.text
    } else if app.isSystem {
        text = "Системная служба macOS. Нужна системе для работы."
    } else if app.isGUI {
        text = "Программа, которую вы запустили."
    } else {
        text = "Фоновый процесс, его запустила программа или установленная утилита."
    }
    return text
}

func explain(_ app: AppUsage) -> String {
    var text = systemSummary(app)
    if app.processCount > 1 {
        text += app.isGUI ? " Процессов: \(app.processCount). Это вкладки, расширения и помощники программы, они посчитаны вместе."
                          : " Процессов в группе: \(app.processCount)."
    }
    text += app.isSystem ? " 🔒 Системный. Правый клик — что делать." : (app.canQuit ? " Можно завершить крестиком справа." : "")
    return text
}

// MARK: - Интерфейс

/// Тёмная графитовая палитра
enum Theme {
    static func hex(_ v: UInt32, _ a: Double = 1) -> Color {
        Color(.sRGB, red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255,
              blue: Double(v & 0xFF) / 255, opacity: a)
    }
    static let background = hex(0x1C1D20)
    static let card       = hex(0x26282C)
    static let cardHover  = hex(0x313339)
    static let stroke     = hex(0x3A3D43)
    static let track      = hex(0x34363B)
    static let selected      = hex(0x4A4D55)
    static let text       = hex(0xE8E9EB)
    static let secondary  = hex(0x9A9DA3)
    static let green      = hex(0x5FD38D)
    static let amber      = hex(0xF5B041)
    static let red        = hex(0xFF6B6B)
    static let blue       = hex(0x6AAEFF)
}

func formatBytes(_ b: Int) -> String {
    let gb = Double(b) / 1_073_741_824
    if gb >= 1 { return String(format: "%.1f ГБ", gb) }
    return String(format: "%.0f МБ", Double(b) / 1_048_576)
}

enum SortMode: String, CaseIterable {
    case cpu = "Сейчас", time = "С запуска", memory = "Память"
}

struct Bar: View {
    let fraction: Double
    let color: Color
    var animated = true
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                Capsule().fill(LinearGradient(colors: [color.opacity(0.65), color],
                                              startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(3, geo.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: 6)
        .animation(animated ? .easeOut(duration: 0.4) : nil, value: fraction)
    }
}

struct LoadTab: View {
    // Не подписываемся на monitor напрямую: перерисовкой управляет pulse, он молчит, пока окно закрыто
    let monitor: Monitor
    let temps = TempSensors.shared
    @ObservedObject var pulse = MainPulse.shared
    @State private var sort: SortMode = .cpu
    @State private var hovered: String?
    @State private var showSystem = true
    @State private var order: [String] = []
    @State private var lastOrder = Date.distantPast
    @State private var listHovered = false
    static let rowCount = 10

    /// Свежий порядок по выбранной сортировке
    func computeOrder() -> [String] {
        let base = showSystem ? monitor.apps : monitor.apps.filter { !$0.isSystem }
        let list: [AppUsage]
        switch sort {
        case .cpu: list = base.sorted { ($0.cpu, $0.memoryBytes) > ($1.cpu, $1.memoryBytes) }
        case .memory: list = base.sorted { $0.memoryBytes > $1.memoryBytes }
        case .time: list = base.sorted { $0.cpuTime > $1.cpuTime }
        }
        return list.prefix(Self.rowCount).map(\.id)
    }

    /// Порядок обновляется раз в 12 секунд с плавной анимацией, цифры — каждые 2 секунды (пока окно открыто)
    var sorted: [AppUsage] {
        let byID = Dictionary(monitor.apps.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let ids = order.isEmpty ? computeOrder() : order
        return ids.compactMap { byID[$0] }
    }

    func reorder() {
        lastOrder = Date()
        withAnimation(.easeInOut(duration: 0.35)) { order = computeOrder() }
    }

    var hoveredApp: AppUsage? { hovered.flatMap { id in monitor.apps.first { $0.id == id } } }

    var topCulprit: AppUsage? {
        guard let t = monitor.apps.max(by: { $0.cpu < $1.cpu }), t.cpu >= 50 else { return nil }
        return t
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            heatCard
            if let t = topCulprit { culpritCard(t) } else { calmCard }
            gauges
            HStack(spacing: 10) {
                Segmented(options: SortMode.allCases, title: { $0.rawValue }, selection: $sort)
                Toggle("Системные", isOn: $showSystem).toggleStyle(.checkbox).controlSize(.small)
                    .help("Показывать системные процессы macOS")
            }

            VStack(spacing: 0) {
                ForEach(sorted) { app in row(app) }
                Spacer(minLength: 0)
            }
            .padding(4)
            .frame(height: CGFloat(Self.rowCount) * 41 + 8, alignment: .top)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
            .onHover { inside in
                listHovered = inside
                if !inside { hovered = nil }
            }

            infoPanel
        }
        .onReceive(pulse.$count) { _ in
            // Цифры обновляются каждые 2 с, а порядок строк — раз в 12 с.
            // Пока курсор над списком, строки не двигаются, чтобы можно было прочитать пояснение.
            // Сразу после открытия окна сортируем при каждом обновлении: прежний порядок уже устарел.
            let now = Date()
            let justOpened = now.timeIntervalSince(pulse.openedAt) < 5
            if order.isEmpty || (!listHovered && (justOpened || now.timeIntervalSince(lastOrder) >= 11.5)) { reorder() }
        }
        .onChange(of: sort) { _ in reorder() }
        .onChange(of: showSystem) { _ in reorder() }
        .onAppear { reorder() }
    }

    var heatCard: some View {
        HStack(spacing: 10) {
            Image(systemName: monitor.heat.symbol)
                .font(.title2).foregroundStyle(monitor.heat.color)
                .frame(width: 34, height: 34)
                .background(Circle().fill(monitor.heat.color.opacity(0.18)))
            VStack(alignment: .leading, spacing: 1) {
                Text(monitor.heat.title).font(.headline)
                Text(heatHint).font(.caption).foregroundStyle(Theme.secondary)
            }
            Spacer()
            if temps.available {
                VStack(alignment: .trailing, spacing: 2) {
                    HStack(spacing: 6) {
                        TempSparkline(values: temps.history).frame(width: 46, height: 18)
                        Text(TempSensors.text(temps.cpu)).font(.title2.monospacedDigit()).bold()
                            .foregroundStyle(TempSensors.color(temps.cpu))
                    }
                    Text("батарея \(TempSensors.text(temps.battery)) · SSD \(TempSensors.text(temps.ssd))")
                        .font(.caption2).foregroundStyle(Theme.secondary)
                }
                .help("Температура процессора по самому горячему датчику, график — за последние 5 минут.\nДо 65° — спокойно, 65–85° — под нагрузкой, выше 85° — Mac начнёт сбрасывать частоты.")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(monitor.heat.color.opacity(0.10)))
    }

    var heatHint: String {
        switch monitor.heat {
        case .nominal: return "Оценка macOS"
        case .fair: return "Нагрелся, скорость полная"
        case .serious: return "macOS снижает скорость"
        case .critical: return "Закройте тяжёлые программы"
        }
    }

    var calmCard: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.green)
            VStack(alignment: .leading, spacing: 1) {
                Text("Ничего не грузит процессор сильно").font(.callout).bold()
                Text("Тяжёлые программы появятся здесь").font(.caption).foregroundStyle(Theme.secondary)
            }
            Spacer()
        }
        .padding(10)
        .frame(height: 58)
        .background(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.stroke))
    }

    func culpritCard(_ t: AppUsage) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.amber)
            VStack(alignment: .leading, spacing: 1) {
                Text("Больше всех грузит: \(t.name)").font(.callout).bold().lineLimit(1)
                Text(String(format: "%.0f%% процессора (≈ %.1f ядра)", t.cpu, t.cpu / 100)
                     + (LoadAlerts.shared.sustained(t.id).map { $0 >= 60 ? " · уже \(Int($0 / 60)) мин" : "" } ?? ""))
                    .font(.caption).foregroundStyle(Theme.secondary)
            }
            Spacer()
            if t.canQuit {
                Button("Завершить") { monitor.confirmQuit(t) }
                    .controlSize(.small).tint(Theme.red).buttonStyle(.borderedProminent)
            } else if t.isSystem {
                Button("Что делать") { showAdvice(t) }.controlSize(.small)
            }
        }
        .padding(10)
        .frame(height: 58)
        .help(explain(t))
        .background(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.amber.opacity(0.5)))
    }

    var gauges: some View {
        let cpuFrac = monitor.totalCPU / Double(monitor.cores * 100)
        let memFrac = Double(monitor.usedMemory) / Double(max(1, monitor.totalMemory))
        return HStack(spacing: 12) {
            gauge("Процессор", value: String(format: "%.0f%%", cpuFrac * 100),
                  sub: "\(monitor.cores) ядер", frac: cpuFrac,
                  color: cpuFrac > 0.6 ? Theme.red : cpuFrac > 0.3 ? Theme.amber : Theme.green)
            gauge("Память", value: formatBytes(monitor.usedMemory),
                  sub: "из \(formatBytes(monitor.totalMemory))", frac: memFrac,
                  color: memFrac > 0.85 ? Theme.red : memFrac > 0.7 ? Theme.amber : Theme.blue)
        }
    }

    func gauge(_ title: String, value: String, sub: String, frac: Double, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.caption).foregroundStyle(Theme.secondary)
                Spacer()
                Text(sub).font(.caption2).foregroundStyle(Theme.secondary)
            }
            Text(value).font(.title3.monospacedDigit()).bold()
            Bar(fraction: frac, color: color)
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.card))
    }

    /// Пояснение к строке под курсором. Высота постоянная, чтобы окно не прыгало.
    var infoPanel: some View {
        Group {
            if let app = hoveredApp {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: app.isSystem ? "lock.fill" : "info.circle.fill")
                        .foregroundStyle(app.isSystem ? Theme.secondary : Theme.blue)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(app.name).font(.caption).bold().lineLimit(1)
                            Spacer(minLength: 8)
                            Text("\(formatDuration(app.cpuTime)) ЦП за \(formatDuration(app.age))")
                                .font(.caption2.monospacedDigit()).lineLimit(1).fixedSize()
                                .foregroundStyle(app.heavyOverTime ? Theme.amber : Theme.secondary)
                        }
                        Text(explain(app)).font(.caption).lineLimit(4).foregroundStyle(Theme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    legend
                    Text("Наведите на строку, чтобы узнать, что это за процесс. Пока курсор над списком, строки стоят на месте.")
                        .font(.caption2).foregroundStyle(Theme.secondary)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 86, maxHeight: 86, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
    }

    var legend: some View {
        HStack(spacing: 12) {
            ForEach([Level.low, .high, .critical], id: \.title) { l in
                HStack(spacing: 4) {
                    Circle().fill(l.color).frame(width: 7, height: 7)
                    Text(l.title)
                }
            }
            Spacer()
            Text("100% = одно ядро").foregroundStyle(Theme.secondary)
        }
        .font(.caption2)
    }

    func row(_ app: AppUsage) -> some View {
        let level = Level(cpu: app.cpu)
        let isHover = hovered == app.id
        let frac: Double
        switch sort {
        case .cpu: frac = app.cpu / 100
        case .memory: frac = Double(app.memoryBytes) / Double(max(1, sorted.first?.memoryBytes ?? 1))
        case .time: frac = app.cpuTime / max(1, sorted.first?.cpuTime ?? 1)
        }
        let barColor: Color = sort == .cpu ? level.color : (sort == .time && app.heavyOverTime ? Theme.amber : Theme.blue)

        return HStack(spacing: 8) {
            Group {
                if let icon = app.icon { Image(nsImage: icon).resizable() }
                else {
                    Image(systemName: app.isSystem ? "gearshape.fill" : "terminal")
                        .foregroundStyle(Theme.secondary)
                }
            }
            .frame(width: 20, height: 20)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(app.name).lineLimit(1).truncationMode(.middle)
                    if app.processCount > 1 {
                        Text("\(app.processCount)")
                            .font(.caption2).foregroundStyle(Theme.secondary)
                            .padding(.horizontal, 4)
                            .background(Capsule().fill(Theme.track))
                            .help("Процессов в группе: \(app.processCount)")
                    }
                    if app.isSystem {
                        Image(systemName: "lock.fill").font(.system(size: 8)).foregroundStyle(Theme.secondary)
                            .help("Системный процесс macOS: завершать нельзя")
                    }
                    Spacer(minLength: 4)
                    if app.cpuTime >= 60 {
                        Text(formatDuration(app.cpuTime)).font(.caption2.monospacedDigit()).fixedSize()
                            .foregroundStyle(app.heavyOverTime ? Theme.amber : Theme.secondary)
                            .help(app.cpuTimeHint)
                    }
                }
                Bar(fraction: frac, color: barColor)
            }

            VStack(alignment: .trailing, spacing: 1) {
                Text(String(format: "%.0f%%", app.cpu))
                    .font(.callout.monospacedDigit()).bold()
                    .foregroundStyle(level == .low ? Theme.text : level.color)
                Text(formatBytes(app.memoryBytes))
                    .font(.caption.monospacedDigit()).foregroundStyle(Theme.secondary)
            }
            .frame(width: 64, alignment: .trailing)

            ZStack {
                if app.canQuit && isHover {
                    Button { monitor.confirmQuit(app) } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 15))
                    }
                    .buttonStyle(.plain).foregroundStyle(Theme.red)
                    .help("Завершить \(app.name)")
                }
            }
            .frame(width: 18)
        }
        .padding(.horizontal, 8)
        .frame(height: 41)
        .background(RoundedRectangle(cornerRadius: 8).fill(isHover ? Theme.cardHover : .clear))
        .contentShape(Rectangle())
        .onHover { hovered = $0 ? app.id : (hovered == app.id ? nil : hovered) }
        .contextMenu {
            if app.canQuit {
                Button("Завершить…") { monitor.confirmQuit(app) }
            }
            if app.isSystem {
                Button("Что это и что делать") { showAdvice(app) }
            }
            if app.isGUI {
                Button("Показать программу") {
                    NSRunningApplication(processIdentifier: app.mainPID)?.activate()
                }
            }
            if app.id.hasPrefix("/") && !app.id.contains("@") {
                Button("Показать в Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: app.id)])
                }
            }
        }
    }
}

// MARK: - Плавающее окошко на рабочем столе

private struct FloatSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}

struct FloatingView: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var controller = FloatingController.shared
    @ObservedObject var shots = ScreenshotStore.shared
    @ObservedObject var shelf = ShelfStore.shared
    @ObservedObject var temps = TempSensors.shared
    @ObservedObject var awake = KeepAwake.shared
    @AppStorage(FloatBlocks.loadKey) private var showLoad = true
    @AppStorage(FloatBlocks.shotsKey) private var showShots = true
    @AppStorage(FloatBlocks.shelfKey) private var showShelf = true

    static let width: CGFloat = 250
    /// Ширина плитки снимка: (250 − отступы 24 − промежутки 12) / 3
    static let tileWidth: CGFloat = (width - 24 - 12) / 3

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if showLoad { loadBlock }
            if showShots { divider; shotsBlock }
            if showShelf { divider; shelfBlock }
        }
        .padding(12)
        .frame(width: Self.width)
        .foregroundStyle(Theme.text)
        .background(Theme.background.opacity(0.95), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(monitor.heat.color.opacity(0.45), lineWidth: 1))
        .overlay(ToastOverlay())
        .environment(\.colorScheme, .dark)
        .contextMenu {
            Button(controller.pinned ? "Открепить (ездить за мной)" : "Закрепить на этом рабочем столе") {
                controller.setPinned(!controller.pinned)
            }
            Divider()
            Toggle("Нагрузка", isOn: $showLoad)
            Toggle("Скриншоты", isOn: $showShots)
            Toggle("Полка", isOn: $showShelf)
            Divider()
            Button("Скрыть окошко") { FloatingController.shared.hide() }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { Color.clear.preference(key: FloatSizeKey.self, value: $0.size) })
        .onPreferenceChange(FloatSizeKey.self) { size in
            Task { @MainActor in FloatingController.shared.fit(size) }
        }
    }

    var divider: some View { Rectangle().fill(Theme.stroke).frame(height: 1) }

    var header: some View {
        HStack(spacing: 6) {
            Image(systemName: monitor.heat.symbol).foregroundStyle(monitor.heat.color)
            Text(monitor.heat.title).font(.caption).bold().lineLimit(1)
            if temps.available {
                Text(TempSensors.text(temps.cpu)).font(.caption.monospacedDigit()).bold()
                    .foregroundStyle(TempSensors.color(temps.cpu))
                    .tip("Температура процессора", .below)
            }
            if awake.isOn {
                Image(systemName: "cup.and.saucer.fill").font(.system(size: 10)).foregroundStyle(Theme.amber)
                    .tip("Не засыпать: \(awake.status)", .below)
            }
            Spacer()
            Button { controller.setPinned(!controller.pinned) } label: {
                Image(systemName: controller.pinned ? "pin.fill" : "pin")
                    .font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(controller.pinned ? 0 : 45))
            }
            .buttonStyle(.plain)
            .foregroundStyle(controller.pinned ? Theme.amber : Theme.secondary)
            .tip(controller.pinned ? "Закреплено здесь · открепить" : "Закрепить на этом столе", .below, align: .trailing,
                 hovering: TipTest.on)
            Button { FloatingController.shared.hide() } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(.plain).foregroundStyle(Theme.secondary).tip("Скрыть окошко", .below, align: .trailing)
        }
    }

    var loadBlock: some View {
        let cpuFrac = monitor.totalCPU / Double(monitor.cores * 100)
        let memFrac = Double(monitor.usedMemory) / Double(max(1, monitor.totalMemory))
        let top = Array(monitor.apps.sorted { $0.cpu > $1.cpu }.prefix(3))
        return VStack(alignment: .leading, spacing: 8) {
            mini("CPU", String(format: "%.0f%%", cpuFrac * 100), cpuFrac,
                 cpuFrac > 0.6 ? Theme.red : cpuFrac > 0.3 ? Theme.amber : Theme.green)
            mini("RAM", formatBytes(monitor.usedMemory), memFrac,
                 memFrac > 0.85 ? Theme.red : memFrac > 0.7 ? Theme.amber : Theme.blue)
            ForEach(top) { app in
                let level = Level(cpu: app.cpu)
                HStack(spacing: 6) {
                    Group {
                        if let icon = app.icon { Image(nsImage: icon).resizable() }
                        else { Image(systemName: "gearshape.fill").foregroundStyle(Theme.secondary) }
                    }
                    .frame(width: 14, height: 14)
                    Text(app.name).font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(String(format: "%.0f%%", app.cpu))
                        .font(.caption.monospacedDigit()).bold()
                        .foregroundStyle(level == .low ? Theme.text : level.color)
                }
                .help(explain(app))
                .contextMenu {
                    if app.canQuit { Button("Завершить…") { monitor.confirmQuit(app) } }
                }
            }
        }
    }

    var shotsBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            blockTitle("Скриншоты", symbol: "camera.viewfinder") {
                if !shots.items.isEmpty {
                    FloatDragAll(urls: { shots.items.prefix(3).map(\.url) }, help: "Потяните — 3 последних снимка")
                }
            }
            if shots.accessDenied {
                Text("Нет доступа к папке снимков. Откройте вкладку «Скриншоты» в главном окне.")
                    .font(.caption2).foregroundStyle(Theme.secondary)
            } else if shots.items.isEmpty {
                Text("Сделайте снимок (⇧⌘4), он появится здесь").font(.caption2).foregroundStyle(Theme.secondary)
            } else {
                HStack(spacing: 6) {
                    ForEach(shots.items.prefix(3)) { ShotTile(item: $0, height: 54, width: Self.tileWidth, showCaption: false) }
                }
            }
        }
    }

    var shelfBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            blockTitle(shelf.items.isEmpty ? "Полка" : "Полка · \(shelf.items.count)", symbol: "tray.full") {
                if !shelf.items.isEmpty {
                    FloatDragAll(urls: { shelf.items }, help: "Потяните — всё с полки")
                    Button { shelf.clear() } label: { Image(systemName: "trash").font(.system(size: 10)) }
                        .buttonStyle(.plain).foregroundStyle(Theme.secondary).tip("Очистить полку", align: .trailing)
                }
            }
            ForEach(shelf.items.prefix(4), id: \.self) { url in
                ShelfRow(url: url).font(.caption)
            }
            if shelf.items.count > 4 {
                Text("и ещё \(shelf.items.count - 4)…").font(.caption2).foregroundStyle(Theme.secondary)
            }
            ShelfDropZone(compact: true)
        }
    }

    func blockTitle<Trailing: View>(_ title: String, symbol: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.caption2)
            Text(title).font(.caption).bold()
            Spacer()
            trailing()
        }
        .foregroundStyle(Theme.secondary)
    }

    func mini(_ title: String, _ value: String, _ frac: Double, _ color: Color) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.caption2).foregroundStyle(Theme.secondary).frame(width: 28, alignment: .leading)
            Bar(fraction: frac, color: color, animated: false)
            Text(value).font(.caption.monospacedDigit()).frame(width: 50, alignment: .trailing)
        }
    }
}

/// Маленькая «ручка» в заголовке блока: тянете её — уезжают все файлы блока.
struct FloatDragAll: View {
    let urls: () -> [URL]
    let help: String
    @State private var hover = false
    var body: some View {
        Image(systemName: "hand.draw.fill")
            .font(.system(size: 11))
            .foregroundStyle(hover ? Theme.blue : Theme.secondary)
            .frame(width: 18, height: 16)
            .fileDrag(urls: urls, onClick: { FileActions.copy(urls()) }, onHover: { hover = $0 })
            .tip(help, align: .trailing, hovering: hover)
    }
}

@MainActor
final class FloatingController: ObservableObject {
    static let shared = FloatingController()
    private var panel: NSPanel?
    /// Закреплено: окошко живёт на одном рабочем столе. Откреплено: ездит за вами по всем столам.
    @Published var pinned: Bool = UserDefaults.standard.bool(forKey: "floatingPinned")

    func setPinned(_ value: Bool) {
        pinned = value
        UserDefaults.standard.set(value, forKey: "floatingPinned")
        applyBehavior()
    }

    private func applyBehavior() {
        guard let p = panel else { return }
        // .managed = окно принадлежит текущему рабочему столу (как обычное окно)
        p.collectionBehavior = pinned ? [.managed, .fullScreenAuxiliary]
                                      : [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
    }
    weak var monitor: Monitor?
    var onChange: ((Bool) -> Void)?
    private var moveObserver: NSObjectProtocol?

    var isVisible: Bool { panel?.isVisible ?? false }

    func show() {
        guard let monitor else { return }
        if panel == nil {
            let host = NSHostingView(rootView: FloatingView(monitor: monitor))
            host.sizingOptions = []   // размер окна задаём сами (fit), привязав его к верхнему краю
            host.setFrameSize(host.fittingSize)
            let p = NSPanel(contentRect: host.frame,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.contentView = host
            p.appearance = NSAppearance(named: .darkAqua)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .floating
            p.isMovableByWindowBackground = true
            p.hidesOnDeactivate = false
            // Запоминаем верхний левый угол сами: высота окошка меняется, а верх должен стоять на месте
            p.setFrameTopLeftPoint(savedTopLeft() ?? defaultTopLeft(width: FloatingView.width))
            moveObserver = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: p, queue: .main) { [weak p] _ in
                guard let p else { return }
                UserDefaults.standard.set(NSStringFromPoint(NSPoint(x: p.frame.minX, y: p.frame.maxY)), forKey: "floatTopLeft")
            }
            UserDefaults.standard.removeObject(forKey: "NSWindow Frame HeatWatchFloating")  // старый способ, сбивал положение
            panel = p
            applyBehavior()
        }
        panel?.orderFrontRegardless()
        UserDefaults.standard.set(true, forKey: "floatingVisible")
        onChange?(true)
    }

    func hide() {
        // Не просто прячем, а убираем совсем: спрятанное окошко продолжало бы перерисовываться
        if let p = panel {
            p.orderOut(nil)
            panel = nil
            if let o = moveObserver { NotificationCenter.default.removeObserver(o); moveObserver = nil }
            DispatchQueue.main.async { p.contentView = nil }
        }
        UserDefaults.standard.set(false, forKey: "floatingVisible")
        onChange?(false)
    }

    func toggle() { isVisible ? hide() : show() }

    /// Для проверки: снимок настоящего окна (как его рисует AppKit)
    func debugCapture(to path: String) {
        guard let p = panel, let v = p.contentView else { return }
        print("panel frame:", p.frame, "content:", v.frame, "fitting:", v.fittingSize)
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    private func defaultTopLeft(width: CGFloat) -> NSPoint {
        let f = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        return NSPoint(x: f.maxX - width - 20, y: f.maxY - 20)
    }

    /// Сохранённый угол, если он всё ещё на каком-нибудь экране (иначе вернём окошко в угол)
    private func savedTopLeft() -> NSPoint? {
        guard let str = UserDefaults.standard.string(forKey: "floatTopLeft") else { return nil }
        let pt = NSPointFromString(str)
        let probe = NSPoint(x: pt.x + 40, y: pt.y - 20)   // точка внутри заголовка окошка
        return NSScreen.screens.contains { $0.visibleFrame.contains(probe) } ? pt : nil
    }

    /// Подгоняем окно под содержимое, сохраняя положение верхнего края
    func fit(_ size: CGSize) {
        guard let p = panel, size.width > 0, size.height > 0 else { return }
        var f = p.frame
        guard abs(f.width - size.width) > 0.5 || abs(f.height - size.height) > 0.5 else { return }
        let top = f.maxY
        f.size = size
        f.origin.y = top - size.height
        p.setFrame(f, display: true)
    }
}

struct MenuLabel: View {
    @ObservedObject var state = MenuState.shared
    @ObservedObject var awake = KeepAwake.shared
    @AppStorage("menuTemp") private var menuTemp = true
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: state.content.symbol)
            if menuTemp, let t = state.content.temp { Text(t) }
            if awake.isOn { Image(systemName: "cup.and.saucer.fill") }
            if let top = state.content.top { Text(top) }
        }
    }
}

@main
struct DeckhandApp: App {
    // Не @StateObject: иначе каждое обновление данных перестраивает всё приложение целиком
    private static let monitor = Monitor()

    init() {
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        _ = ScreenshotStore.shared   // начинаем следить за папкой снимков сразу при запуске
        _ = ShelfStore.shared
        // Режим проверки: Deckhand --dump печатает таблицу и выходит
        guard CommandLine.arguments.contains("--dump") else { return }
        let m = Monitor()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
            print("heat:", m.heat.rawValue, String(format: "totalCPU %.0f%%", m.totalCPU), "mem", formatBytes(m.usedMemory))
            for a in m.apps.sorted(by: { $0.cpu > $1.cpu }).prefix(12) {
                print(String(format: "%6.1f%%  %8@  x%-3d %@ %@ %@", a.cpu, formatBytes(a.memoryBytes), a.processCount,
                             a.name, a.isSystem ? "[sys]" : "", a.isGUI ? "[gui]" : ""))
            }
            print("-- top memory")
            for a in m.apps.sorted(by: { $0.memoryBytes > $1.memoryBytes }).prefix(6) {
                print(String(format: "%8@  %@", formatBytes(a.memoryBytes), a.name))
            }
            if let first = ScreenshotStore.shared.items.first {
                Task { @MainActor in
                    let img = await Thumbs.shared.thumbnail(first.url)
                    let isIcon = img.size.width <= 32 || img.representations.contains { $0 is NSPDFImageRep }
                    print("thumb test:", first.url.lastPathComponent, img.size, isIcon ? "ICON" : "OK")
                }
            }
            if CommandLine.arguments.contains("--awake-test") {
                KeepAwake.shared.start(minutes: 1)
                let t = Process(); t.executableURL = URL(fileURLWithPath: "/usr/bin/pmset"); t.arguments = ["-g", "assertions"]
                let pipe = Pipe(); t.standardOutput = pipe; try? t.run(); t.waitUntilExit()
                let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                print("awake holding:", KeepAwake.shared.holding, "| in pmset:", out.contains("Deckhand"))
                KeepAwake.shared.stop()
                print("awake after stop:", KeepAwake.shared.holding)
            }
            print("-- explanations")
            for a in m.apps.sorted(by: { $0.cpu > $1.cpu }).prefix(8) { print("•", a.name, "→", explain(a)) }
            // Deckhand --dump --tab-test disk files|apps out.png : настоящий снимок главного окна на вкладке
            if let i = CommandLine.arguments.firstIndex(of: "--tab-test"), i + 3 < CommandLine.arguments.count {
                let tabName = CommandLine.arguments[i + 1], sub = CommandLine.arguments[i + 2], out = CommandLine.arguments[i + 3]
                Task { @MainActor in
                    let savedTab = UserDefaults.standard.string(forKey: "mainTab")
                    let savedMode = UserDefaults.standard.string(forKey: "diskMode")
                    UserDefaults.standard.set(tabName, forKey: "mainTab")
                    if tabName == "disk" {
                        UserDefaults.standard.set(sub == "apps" ? DiskMode.apps.rawValue : DiskMode.files.rawValue, forKey: "diskMode")
                    }
                    let host = NSHostingView(rootView: MainView(monitor: m))
                    host.setFrameSize(host.fittingSize)
                    let w = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                    w.contentView = host
                    w.setFrameOrigin(NSPoint(x: -5000, y: -5000))
                    w.orderFrontRegardless()
                    let start = Date()
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    while (DiskStore.shared.scanningFiles || DiskStore.shared.scanningApps) && Date().timeIntervalSince(start) < 120 {
                        try? await Task.sleep(nanoseconds: 500_000_000)
                    }
                    let d = DiskStore.shared
                    print(String(format: "scan %.1fs: files=%d apps=%d free=%@", Date().timeIntervalSince(start),
                                 d.files.count, d.apps.count, formatSize(d.volumeFree)))
                    for f in d.files.prefix(5) { print("  file", formatSize(f.size), f.kind.rawValue, usedAgo(f.lastUsed), f.url.lastPathComponent) }
                    for a in d.apps.prefix(5) { print("  app", formatSize(a.total), "=", formatSize(a.appBytes), "+", formatSize(a.dataBytes), a.name) }
                    for item in ScreenshotStore.shared.items.prefix(12) { _ = await Thumbs.shared.thumbnail(item.url) }
                    for f in d.files.prefix(14) { _ = await Thumbs.shared.thumbnail(f.url) }
                    if CommandLine.arguments.contains("--confirm") {   // проверка окна подтверждения (ничего не удаляет)
                        d.selection = Set(d.files.prefix(2).map(\.id))
                        print("confirm in window:", ConfirmCenter.shared.mainVisible)
                        if ConfirmCenter.shared.mainVisible { d.confirmTrashSelected() }
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                    }
                    UserDefaults.standard.set(savedTab ?? "load", forKey: "mainTab")
                    UserDefaults.standard.set(savedMode ?? DiskMode.files.rawValue, forKey: "diskMode")
                    exit(0)
                }
                return
            }
            if let i = CommandLine.arguments.firstIndex(of: "--panel-test"), i + 1 < CommandLine.arguments.count {
                let out = CommandLine.arguments[i + 1]
                Task { @MainActor in
                    for item in ScreenshotStore.shared.items.prefix(3) { _ = await Thumbs.shared.thumbnail(item.url) }
                    FloatingController.shared.monitor = m
                    TipTest.on = CommandLine.arguments.contains("--tip")
                    FloatingController.shared.show()
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    FloatingController.shared.debugCapture(to: out)
                    if TipTest.on {
                        print("tip frame:", TipWindow.shared.lastFrame, "owner:", TipWindow.shared.owner != nil)
                        TipWindow.shared.capture(to: out + ".tip.png")
                    }
                    // Главное окно на вкладке «Скриншоты» — тоже настоящим AppKit-рендером
                    let saved = UserDefaults.standard.string(forKey: "mainTab")
                    UserDefaults.standard.set(MainTab.shots.rawValue, forKey: "mainTab")
                    for item in ScreenshotStore.shared.items.prefix(12) { _ = await Thumbs.shared.thumbnail(item.url) }
                    let host = NSHostingView(rootView: MainView(monitor: m))
                    host.setFrameSize(host.fittingSize)
                    let w = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                    w.contentView = host
                    w.setFrameOrigin(NSPoint(x: -5000, y: -5000))
                    w.orderFrontRegardless()
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out + ".main.png"))
                    }
                    UserDefaults.standard.set(saved ?? "load", forKey: "mainTab")
                    exit(0)
                }
                return
            }
            if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
                Snapshot.on = true
                let savedTab = UserDefaults.standard.string(forKey: "mainTab")
                for t in MainTab.allCases {
                    UserDefaults.standard.set(t.rawValue, forKey: "mainTab")
                    let r = ImageRenderer(content: MainView(monitor: m).background(Theme.background))
                    r.scale = 2
                    if let img = r.nsImage, let tiff = img.tiffRepresentation,
                       let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1] + ".\(t.rawValue).png"))
                    }
                }
                UserDefaults.standard.set(savedTab ?? "load", forKey: "mainTab")
                let r2 = ImageRenderer(content: FloatingView(monitor: m).padding(20).background(Color.teal.opacity(0.5)))
                r2.scale = 2
                if let img = r2.nsImage, let tiff = img.tiffRepresentation,
                   let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1] + ".float.png"))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { exit(0) }
        }
    }
    var body: some Scene {
        MenuBarExtra {
            MainView(monitor: Self.monitor)
        } label: {
            MenuLabel()
        }
        .menuBarExtraStyle(.window)
    }
}
