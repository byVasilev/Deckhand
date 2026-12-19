// Место на диске: самые большие файлы и программы вместе с их данными.
import SwiftUI
import AppKit
import CoreServices

// MARK: - Модель

enum FileKind: String, CaseIterable, Identifiable {
    case all, video, screen, installer, archive, other
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "Все"
        case .video: return "Видео"
        case .screen: return "Записи экрана"
        case .installer: return "Установщики"
        case .archive: return "Архивы"
        case .other: return "Другое"
        }
    }
    var symbol: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .video: return "film"
        case .screen: return "record.circle"
        case .installer: return "shippingbox"
        case .archive: return "doc.zipper"
        case .other: return "doc"
        }
    }
}

enum AgeFilter: String, CaseIterable, Identifiable {
    case any, months3, year1
    var id: String { rawValue }
    var title: String {
        switch self {
        case .any: return "Любые"
        case .months3: return "Не открывались 3+ мес."
        case .year1: return "Не открывались 1+ год"
        }
    }
    var seconds: TimeInterval? {
        switch self { case .any: return nil; case .months3: return 90 * 86400; case .year1: return 365 * 86400 }
    }
}

struct BigFile: Identifiable, Hashable {
    let url: URL
    let size: Int64
    let lastUsed: Date?
    let kind: FileKind
    var id: String { url.path }
}

struct AppSize: Identifiable {
    let url: URL
    let name: String
    let bundleID: String?
    let appBytes: Int64
    let dataBytes: Int64
    let cacheBytes: Int64
    let dataFolders: [URL]
    let cacheFolders: [URL]
    let lastUsed: Date?
    var id: String { url.path }
    var total: Int64 { appBytes + dataBytes }
}

func formatSize(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

// MARK: - Сбор данных (вне главного потока)

enum DiskScanner {
    static let home = FileManager.default.homeDirectoryForCurrentUser

    /// Последнее открытие файла по данным Spotlight; если нет — дата изменения
    static func lastUsed(_ url: URL) -> Date? {
        if let item = MDItemCreateWithURL(nil, url as CFURL),
           let d = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date { return d }
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    static func kind(of url: URL) -> FileKind {
        let ext = url.pathExtension.lowercased()
        if FileActions.videoExts.contains(ext) || ["mkv", "avi", "webm", "wmv", "flv", "mpg", "mpeg", "ts"].contains(ext) {
            if getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0) >= 0 { return .screen }
            let n = url.lastPathComponent.lowercased()
            if n.hasPrefix("запись экрана") || n.hasPrefix("screen recording") { return .screen }
            return .video
        }
        if ["dmg", "pkg", "mpkg", "iso", "exe", "msi", "apk", "ipa", "xip"].contains(ext) { return .installer }
        if ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz"].contains(ext) { return .archive }
        return .other
    }

    /// Большие файлы в домашней папке через индекс Spotlight: мгновенно, без перебора диска
    static func bigFiles(minBytes: Int64, includeLibrary: Bool) -> [BigFile] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        task.arguments = ["-onlyin", home.path, "kMDItemFSSize >= \(minBytes)"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let paths = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)

        let library = home.appendingPathComponent("Library").path + "/"
        var result: [BigFile] = []
        for p in paths {
            if p.contains(".app/") { continue }                       // внутренности программ — во вкладке «Программы»
            if !includeLibrary && p.hasPrefix(library) { continue }    // служебные данные программ
            if p.contains("/.Trash/") { continue }
            let url = URL(fileURLWithPath: p)
            guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]),
                  v.isRegularFile == true else { continue }
            let size = Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0)
            guard size >= minBytes else { continue }
            result.append(BigFile(url: url, size: size, lastUsed: lastUsed(url), kind: kind(of: url)))
        }
        return result.sorted { $0.size > $1.size }
    }

    /// Размер папки (на диске)
    static func folderSize(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey],
                                                     options: [], errorHandler: { _, _ in true }) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in e {
            total += Int64((try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    static func apps() -> [AppSize] {
        let fm = FileManager.default
        let roots = [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
        var bundles: [URL] = []
        for r in roots {
            let items = (try? fm.contentsOfDirectory(at: r, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for u in items where u.pathExtension == "app" { bundles.append(u) }
            // программы, разложенные по подпапкам (например, /Applications/Utilities)
            for u in items where u.pathExtension.isEmpty {
                let inner = (try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                bundles += inner.filter { $0.pathExtension == "app" }
            }
        }
        let support = home.appendingPathComponent("Library/Application Support")
        let caches = home.appendingPathComponent("Library/Caches")

        var out = [AppSize?](repeating: nil, count: bundles.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: bundles.count) { i in
            let app = bundles[i]
            let bundle = Bundle(url: app)
            let id = bundle?.bundleIdentifier
            let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? app.deletingPathExtension().lastPathComponent
            let fileName = app.deletingPathExtension().lastPathComponent

            func existing(_ base: URL, _ names: [String?]) -> [URL] {
                var seen = Set<String>()
                return names.compactMap { $0 }.filter { seen.insert($0).inserted }.map { base.appendingPathComponent($0) }
                    .filter { FileManager.default.fileExists(atPath: $0.path) }
            }
            // Папки, названные по программе: точное имя, bundle id или имя с приставкой (BlueStacks_nxt)
            func prefixed(_ base: URL) -> [String] {
                let key = fileName.lowercased()
                guard key.count >= 5 else { return [] }
                let all = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
                return all.filter { $0.lowercased().hasPrefix(key) }
            }
            // «Google Chrome» → Google/Chrome: данные по имени производителя
            var vendor: String? = nil
            if let sp = fileName.firstIndex(of: " ") {
                vendor = String(fileName[..<sp]) + "/" + String(fileName[fileName.index(after: sp)...])
            }
            let names = [id, name, fileName, vendor]
            // Некоторые программы (BlueStacks) хранят данные в общей папке для всех пользователей
            let shared = URL(fileURLWithPath: "/Users/Shared/Library/Application Support")
            let data = existing(support, names + prefixed(support)) + existing(shared, names + prefixed(shared))
            let cache = existing(caches, names + prefixed(caches))
            let a = AppSize(url: app, name: name, bundleID: id,
                            appBytes: folderSize(app),
                            dataBytes: (data + cache).reduce(0) { $0 + folderSize($1) },
                            cacheBytes: cache.reduce(0) { $0 + folderSize($1) },
                            dataFolders: data, cacheFolders: cache,
                            lastUsed: lastUsed(app))
            lock.lock(); out[i] = a; lock.unlock()
        }
        return out.compactMap { $0 }.sorted { $0.total > $1.total }
    }

    static func volume() -> (total: Int64, free: Int64) {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys)
        return (Int64(v?.volumeTotalCapacity ?? 0), v?.volumeAvailableCapacityForImportantUsage ?? 0)
    }
}

// MARK: - Хранилище

@MainActor
final class DiskStore: ObservableObject {
    static let shared = DiskStore()

    @Published private(set) var files: [BigFile] = []
    @Published private(set) var apps: [AppSize] = []
    @Published private(set) var scanningFiles = false
    @Published private(set) var scanningApps = false
    @Published private(set) var volumeTotal: Int64 = 0
    @Published private(set) var volumeFree: Int64 = 0
    @Published private(set) var lastScan: Date?
    @Published var includeLibrary = false { didSet { scanFiles() } }
    @Published var selection = Set<String>()

    nonisolated static let minBytes: Int64 = 50 * 1_048_576   // показываем файлы от 50 МБ

    func refreshVolume() {
        let v = DiskScanner.volume()
        volumeTotal = v.total
        volumeFree = v.free
    }

    func scanFiles() {
        guard !scanningFiles else { return }
        scanningFiles = true
        let lib = includeLibrary
        Task.detached(priority: .userInitiated) {
            let list = DiskScanner.bigFiles(minBytes: DiskStore.minBytes, includeLibrary: lib)
            await MainActor.run {
                self.files = list
                self.selection = self.selection.filter { id in list.contains { $0.id == id } }
                self.scanningFiles = false
                self.lastScan = Date()
                self.refreshVolume()
            }
        }
    }

    func scanApps() {
        guard !scanningApps else { return }
        scanningApps = true
        Task.detached(priority: .utility) {
            let list = DiskScanner.apps()
            await MainActor.run { self.apps = list; self.scanningApps = false }
        }
    }

    func scanIfNeeded() {
        refreshVolume()
        if files.isEmpty || (lastScan.map { Date().timeIntervalSince($0) > 300 } ?? true) { scanFiles() }
    }

    // MARK: Действия

    private func trashNow(_ urls: [URL], done: @escaping (Int) -> Void) {
        NSWorkspace.shared.recycle(urls) { moved, _ in
            DispatchQueue.main.async { done(moved.count) }
        }
    }

    /// В Корзину (всегда можно вернуть из Корзины)
    func trash(_ files: [BigFile]) {
        guard !files.isEmpty else { return }
        let total = files.reduce(Int64(0)) { $0 + $1.size }
        trashNow(files.map(\.url)) { moved in
            withAnimation(.easeOut(duration: 0.2)) {
                let gone = Set(files.map(\.id))
                self.files.removeAll { gone.contains($0.id) }
                self.selection.subtract(gone)
            }
            self.refreshVolume()
            Toast.shared.show(moved == files.count
                ? "В Корзине: \(formatSize(total)). Место освободится, когда очистите Корзину"
                : "Перемещено \(moved) из \(files.count)")
        }
    }

    func confirmTrashSelected() {
        let chosen = files.filter { selection.contains($0.id) }
        guard !chosen.isEmpty else { return }
        let total = chosen.reduce(Int64(0)) { $0 + $1.size }
        let names = chosen.prefix(6).map { "• \($0.url.lastPathComponent)" }.joined(separator: "\n")
        ConfirmCenter.shared.ask(
            "Переместить в Корзину \(chosen.count) \(filesWord(chosen.count))?",
            "Всего \(formatSize(total)).\n\n\(names)\(chosen.count > 6 ? "\n…и ещё \(chosen.count - 6)" : "")\n\nФайлы можно будет вернуть из Корзины.",
            buttons: [ConfirmButton(title: "В Корзину", role: .destructive) { self.trash(chosen) },
                      ConfirmButton(title: "Отмена", role: .cancel)])
    }

    func confirmRemoveApp(_ app: AppSize) {
        var info = "Программа (\(formatSize(app.appBytes))) переместится в Корзину."
        if app.dataBytes > 0 {
            info += "\n\nЕё данные и кэш (\(formatSize(app.dataBytes))) тоже можно убрать: настройки, история, загруженные файлы программы пропадут."
        }
        var buttons = [ConfirmButton(title: "Только программу", role: .destructive) { self.removeApp(app, urls: [app.url]) }]
        if app.dataBytes > 0 {
            buttons.append(ConfirmButton(title: "Программу и данные", role: .destructive) {
                self.removeApp(app, urls: [app.url] + app.dataFolders + app.cacheFolders)
            })
        }
        buttons.append(ConfirmButton(title: "Отмена", role: .cancel))
        ConfirmCenter.shared.ask("Удалить «\(app.name)»?", info,
                                 icon: NSWorkspace.shared.icon(forFile: app.url.path), buttons: buttons)
    }

    private func removeApp(_ app: AppSize, urls: [URL]) {
        trashNow(urls) { moved in
            if moved > 0 {
                withAnimation { self.apps.removeAll { $0.id == app.id } }
                Toast.shared.show("«\(app.name)» в Корзине")
            } else {
                Toast.shared.show("Не получилось: возможно, программа запущена или нужна установка администратором")
            }
            self.refreshVolume()
        }
    }

    func confirmClearCache(_ app: AppSize) {
        guard !app.cacheFolders.isEmpty else { return }
        ConfirmCenter.shared.ask(
            "Очистить кэш «\(app.name)»?",
            "Кэш (\(formatSize(app.cacheBytes))) — это временные файлы. Программа создаст их заново, когда понадобятся. Лучше сначала закрыть программу.",
            icon: NSWorkspace.shared.icon(forFile: app.url.path),
            buttons: [ConfirmButton(title: "Очистить", role: .destructive) {
                          self.trashNow(app.cacheFolders) { _ in
                              Toast.shared.show("Кэш «\(app.name)» в Корзине")
                              self.scanApps()
                              self.refreshVolume()
                          }
                      },
                      ConfirmButton(title: "Отмена", role: .cancel)])
    }

    func menu(for f: BigFile) -> [MenuAction] {
        [
            MenuAction(title: "Открыть", symbol: "eye") { FileActions.open(f.url) },
            MenuAction(title: "Показать в Finder", symbol: "folder") { FileActions.reveal([f.url]) },
            MenuAction(title: "Положить на полку", symbol: "tray.and.arrow.down") { ShelfStore.shared.add([f.url]) },
            MenuAction(title: "-") {},
            MenuAction(title: "Переместить в Корзину", symbol: "trash") { self.trash([f]) },
        ]
    }
}

// MARK: - Вкладка «Диск»

enum DiskMode: String, CaseIterable { case files = "Большие файлы", apps = "Программы" }

struct DiskTab: View {
    @ObservedObject var store = DiskStore.shared
    @AppStorage("diskMode") private var mode: DiskMode = .files
    @State private var kind: FileKind = .all
    @State private var age: AgeFilter = .any

    var filtered: [BigFile] {
        store.files.filter { f in
            (kind == .all || f.kind == kind) &&
            (age.seconds.map { s in (f.lastUsed.map { Date().timeIntervalSince($0) } ?? .infinity) >= s } ?? true)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            volumeCard
            Picker("", selection: $mode) {
                ForEach(DiskMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            .frame(maxWidth: .infinity)

            switch mode {
            case .files: filesView
            case .apps: appsView
            }
        }
        .onAppear {
            store.scanIfNeeded()
            if mode == .apps && store.apps.isEmpty { store.scanApps() }
        }
        .onChange(of: mode) { m in if m == .apps && store.apps.isEmpty { store.scanApps() } }
    }

    // MARK: Шкала диска

    var volumeCard: some View {
        let used = max(0, store.volumeTotal - store.volumeFree)
        let frac = store.volumeTotal > 0 ? Double(used) / Double(store.volumeTotal) : 0
        let color: Color = frac > 0.9 ? Theme.red : frac > 0.75 ? Theme.amber : Theme.blue
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: "internaldrive").foregroundStyle(color)
                Text("Свободно \(formatSize(store.volumeFree))").font(.headline)
                Spacer()
                Text("занято \(formatSize(used)) из \(formatSize(store.volumeTotal))")
                    .font(.caption).foregroundStyle(Theme.secondary)
            }
            Bar(fraction: frac, color: color)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.card))
    }

    // MARK: Файлы

    var filesView: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(FileKind.allCases) { k in chip(k) }
                }
            }
            HStack(spacing: 8) {
                Picker("", selection: $age) {
                    ForEach(AgeFilter.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize()
                Toggle("Library", isOn: $store.includeLibrary).toggleStyle(.checkbox)
                    .help("Показывать и служебные данные программ из ~/Library. Удаляйте оттуда, только если уверены")
                Spacer()
                Button { store.scanFiles() } label: { Image(systemName: "arrow.clockwise") }
                    .tip("Искать заново", .below, align: .trailing)
                    .disabled(store.scanningFiles)
            }
            .controlSize(.small)

            summaryBar

            if store.scanningFiles && store.files.isEmpty {
                loading("Ищу большие файлы…")
            } else if filtered.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "checkmark.seal").font(.system(size: 30)).foregroundStyle(Theme.green)
                    Text("Ничего не нашлось").font(.callout).bold()
                    Text("Файлов больше 50 МБ с такими условиями нет").font(.caption).foregroundStyle(Theme.secondary)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 40)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(filtered) { FileRow(file: $0) }
                    }
                    .padding(4)
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
            }
            Text("Показаны файлы от 50 МБ в вашей папке пользователя, по данным Spotlight. «В Корзину» не удаляет навсегда: место освободится после очистки Корзины.")
                .font(.caption2).foregroundStyle(Theme.secondary)
        }
    }

    var summaryBar: some View {
        let total = filtered.reduce(Int64(0)) { $0 + $1.size }
        let chosen = store.files.filter { store.selection.contains($0.id) }
        let chosenSize = chosen.reduce(Int64(0)) { $0 + $1.size }
        return HStack(spacing: 8) {
            if chosen.isEmpty {
                Text("\(filtered.count) файлов · \(formatSize(total))").font(.caption).bold()
                Spacer()
                if !filtered.isEmpty {
                    Button("Выбрать все") { store.selection.formUnion(filtered.map(\.id)) }
                        .buttonStyle(.plain).font(.caption).foregroundStyle(Theme.blue)
                }
            } else {
                Text("Выбрано \(chosen.count) · \(formatSize(chosenSize))").font(.caption).bold()
                Button("Снять") { store.selection.removeAll() }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(Theme.blue)
                Spacer()
                Button { store.confirmTrashSelected() } label: { Label("В Корзину", systemImage: "trash") }
                    .controlSize(.small).buttonStyle(.borderedProminent).tint(Theme.red)
            }
        }
        .frame(height: 22)
    }

    func chip(_ k: FileKind) -> some View {
        let selected = kind == k
        let count = k == .all ? store.files.count : store.files.filter { $0.kind == k }.count
        return Button { kind = k } label: {
            HStack(spacing: 4) {
                Image(systemName: k.symbol)
                Text(k.title)
                if count > 0 { Text("\(count)").foregroundStyle(Theme.secondary) }
            }
            .font(.caption)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Capsule().fill(selected ? Theme.blue.opacity(0.25) : Theme.card))
            .overlay(Capsule().strokeBorder(selected ? Theme.blue : Theme.stroke))
            .foregroundStyle(selected ? Theme.text : Theme.secondary)
        }
        .buttonStyle(.plain)
    }

    // MARK: Программы

    var appsView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                let total = store.apps.reduce(Int64(0)) { $0 + $1.total }
                Text(store.apps.isEmpty ? "Программы" : "\(store.apps.count) программ · \(formatSize(total))")
                    .font(.caption).bold()
                Spacer()
                Button { store.scanApps() } label: { Image(systemName: "arrow.clockwise") }
                    .controlSize(.small).disabled(store.scanningApps).tip("Посчитать заново", .below, align: .trailing)
            }
            if store.scanningApps && store.apps.isEmpty {
                loading("Считаю размер программ… Это займёт до минуты")
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(store.apps) { AppRow(app: $0) }
                    }
                    .padding(4)
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
            }
            Text("Размер = сама программа + её данные и кэш в ~/Library. Правый клик — очистить кэш или удалить программу.")
                .font(.caption2).foregroundStyle(Theme.secondary)
        }
    }

    func loading(_ text: String) -> some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(text).font(.caption).foregroundStyle(Theme.secondary)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 50)
    }
}

// MARK: - Строки

func usedAgo(_ d: Date?) -> String {
    guard let d else { return "не открывался" }
    let days = Int(Date().timeIntervalSince(d) / 86400)
    if days < 1 { return "открывался сегодня" }
    if days < 30 { return "открывался \(days) дн. назад" }
    if days < 365 { return "не открывался \(days / 30) мес." }
    let years = days / 365
    return "не открывался \(years) \(years == 1 ? "год" : (years < 5 ? "года" : "лет"))"
}

struct FileRow: View {
    let file: BigFile
    @ObservedObject var store = DiskStore.shared
    // Наведение считаем по всей строке: и по области с файлом (её отслеживает AppKit),
    // и по кнопкам справа. Небольшая задержка при уходе, чтобы кнопки не мигали при переходе.
    @State private var hover = false
    @State private var overFile = false
    @State private var overRow = false
    @State private var hideWork: DispatchWorkItem?

    private func updateHover() {
        hideWork?.cancel()
        if overFile || overRow { hover = true; return }
        let w = DispatchWorkItem { hover = false }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: w)
    }

    var body: some View {
        let selected = store.selection.contains(file.id)
        let old = file.lastUsed.map { Date().timeIntervalSince($0) > 180 * 86400 } ?? true
        HStack(spacing: 8) {
            Button {
                if selected { store.selection.remove(file.id) } else { store.selection.insert(file.id) }
            } label: {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Theme.blue : Theme.secondary)
            }
            .buttonStyle(.plain)

            HStack(spacing: 8) {
                ThumbView(url: file.url, contentMode: .fill)
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 4) {
                        Text(file.url.deletingLastPathComponent().path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .lineLimit(1).truncationMode(.head)
                        Text("·")
                        Text(usedAgo(file.lastUsed)).foregroundStyle(old ? Theme.amber : Theme.secondary).fixedSize()
                    }
                    .font(.caption2).foregroundStyle(Theme.secondary)
                }
                Spacer(minLength: 4)
                Text(formatSize(file.size)).font(.callout.monospacedDigit()).bold()
                    .foregroundStyle(file.size > 1_073_741_824 ? Theme.amber : Theme.text)
            }
            .contentShape(Rectangle())
            .fileDrag(urls: { [file.url] },
                      onClick: { if selected { store.selection.remove(file.id) } else { store.selection.insert(file.id) } },
                      onDoubleClick: { FileActions.open(file.url) },
                      onHover: { overFile = $0; updateHover() },
                      menu: { store.menu(for: file) })

            // Кнопки справа появляются при наведении: «Показать в Finder» и «В Корзину».
            // Место под них зарезервировано всегда, чтобы строка не дёргалась.
            HStack(spacing: 10) {
                if hover {
                    RevealButton(url: file.url, highlighted: true)
                    Button { store.trash([file]) } label: { Image(systemName: "trash") }
                        .buttonStyle(.plain).foregroundStyle(Theme.red)
                        .tip("В Корзину", .left)
                }
            }
            .frame(width: 44, alignment: .trailing)
        }
        .font(.callout)
        .padding(.horizontal, 6).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Theme.blue.opacity(0.14) : (hover ? Theme.cardHover : .clear)))
        .contentShape(Rectangle())
        .onHover { overRow = $0; updateHover() }
        .help("\(file.url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))\nКлик — выбрать · двойной клик — открыть · 📁 — показать в Finder")
    }
}

/// Кнопка с папкой: открывает Finder на папке файла и выделяет сам файл
struct RevealButton: View {
    let url: URL
    var highlighted = false
    @State private var hover = false
    var body: some View {
        Button { FileActions.reveal([url]) } label: {
            Image(systemName: hover ? "folder.fill" : "folder")
                .font(.system(size: 13))
                .foregroundStyle(hover ? Theme.blue : (highlighted ? Theme.text : Theme.secondary))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .tip("Показать в Finder", .left)
    }
}

struct AppRow: View {
    let app: AppSize
    @ObservedObject var store = DiskStore.shared
    @State private var hover = false

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path)).resizable().frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name).lineLimit(1)
                Text("программа \(formatSize(app.appBytes))" + (app.dataBytes > 0 ? " · данные \(formatSize(app.dataBytes))" : ""))
                    .font(.caption2).foregroundStyle(Theme.secondary).lineLimit(1)
                let old = app.lastUsed.map { Date().timeIntervalSince($0) > 180 * 86400 } ?? true
                Text(usedAgo(app.lastUsed)).font(.caption2)
                    .foregroundStyle(old ? Theme.amber : Theme.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(formatSize(app.total)).font(.callout.monospacedDigit()).bold()
                .foregroundStyle(app.total > 2_147_483_648 ? Theme.amber : Theme.text)
        }
        .font(.callout)
        .padding(.horizontal, 6).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(hover ? Theme.cardHover : .clear))
        .fileDrag(urls: { [] },
                  onDoubleClick: { FileActions.reveal([app.url]) },
                  onHover: { hover = $0 },
                  menu: {
                      var m = [MenuAction(title: "Показать в Finder", symbol: "folder") { FileActions.reveal([app.url]) }]
                      if !app.dataFolders.isEmpty {
                          m.append(MenuAction(title: "Открыть папку данных", symbol: "folder.badge.gearshape") {
                              FileActions.reveal(app.dataFolders) })
                      }
                      if !app.cacheFolders.isEmpty {
                          m.append(MenuAction(title: "Очистить кэш (\(formatSize(app.cacheBytes)))…", symbol: "sparkles") {
                              store.confirmClearCache(app) })
                      }
                      m.append(MenuAction(title: "-") {})
                      m.append(MenuAction(title: "Удалить программу…", symbol: "trash") { store.confirmRemoveApp(app) })
                      return m
                  })
        .help("\(app.url.path)\nПравый клик — очистить кэш или удалить")
    }
}

/// 1 файл, 2 файла, 5 файлов
func filesWord(_ n: Int) -> String {
    let d = n % 10, h = n % 100
    if d == 1 && h != 11 { return "файл" }
    if (2...4).contains(d) && !(12...14).contains(h) { return "файла" }
    return "файлов"
}
