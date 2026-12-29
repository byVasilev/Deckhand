// Скриншоты: следим за папкой, куда macOS сохраняет снимки экрана, и показываем последние.
import SwiftUI
import AppKit

struct ShotItem: Identifiable, Equatable {
    let url: URL
    let date: Date
    var id: String { url.path }
    var isVideo: Bool { FileActions.isVideo(url) }
}

@MainActor
final class ScreenshotStore: ObservableObject {
    static let shared = ScreenshotStore()

    @Published private(set) var items: [ShotItem] = []
    @Published private(set) var folder: URL = ScreenshotStore.screenshotFolder()
    @Published private(set) var accessDenied = false

    private var source: DispatchSourceFileSystemObject?
    private var timer: Timer?
    private var scanning = false

    private init() {
        watch()
        scan()
        // Подстраховка: раз в 30 секунд перечитываем папку (и замечаем, если её сменили в настройках)
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshFolder() }
        }
    }

    /// Папка снимков из настроек macOS (⇧⌘5 → Параметры → Сохранить в), по умолчанию Рабочий стол.
    nonisolated static func screenshotFolder() -> URL {
        if let loc = CFPreferencesCopyAppValue("location" as CFString, "com.apple.screencapture" as CFString) as? String {
            let path = (loc as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
    }

    private func refreshFolder() {
        CFPreferencesAppSynchronize("com.apple.screencapture" as CFString)
        let f = Self.screenshotFolder()
        if f != folder { folder = f; watch() }
        scan()
    }

    private func watch() {
        source?.cancel()
        source = nil
        let path = folder.path
        // Открываем в фоне: пока macOS ждёт ответа на вопрос о доступе к папке, open() не возвращается,
        // и в главном потоке это замораживало всё приложение
        DispatchQueue.global(qos: .utility).async {
            let fd = open(path, O_EVTONLY)
            guard fd >= 0 else { return }
            DispatchQueue.main.async {
                guard self.folder.path == path, self.source == nil else { close(fd); return }
                self.startSource(fd)
            }
        }
    }

    private func startSource(_ fd: Int32) {
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete],
                                                          queue: .main)
        s.setEventHandler { [weak self] in
            // macOS сначала пишет временный файл, поэтому даём ему полсекунды
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.scan() }
        }
        s.setCancelHandler { close(fd) }
        s.resume()
        source = s
        scan()
    }

    func scan() {
        guard !scanning else { return }
        scanning = true
        let folder = self.folder
        Task.detached(priority: .utility) {
            let result = Self.readShots(in: folder)
            await MainActor.run {
                self.scanning = false
                switch result {
                case .success(let list):
                    if self.accessDenied { self.accessDenied = false }
                    if list != self.items { withAnimation(.easeOut(duration: 0.25)) { self.items = list } }
                case .failure:
                    if !self.accessDenied { self.accessDenied = true }
                    if !self.items.isEmpty { self.items = [] }
                }
            }
        }
    }

    nonisolated private static func readShots(in folder: URL) -> Result<[ShotItem], Error> {
        let keys: [URLResourceKey] = [.creationDateKey, .isRegularFileKey]
        do {
            let all = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                  options: [.skipsHiddenFiles])
            // Если снимки складываются в отдельную папку (не Рабочий стол), всё в ней — снимки
            let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
            let dedicated = folder.standardizedFileURL.path != desktop.standardizedFileURL.path
            let shots: [ShotItem] = all.compactMap { url in
                guard dedicated ? isMedia(url) : isScreenshot(url),
                      let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { return nil }
                return ShotItem(url: url, date: v.creationDate ?? .distantPast)
            }
            return .success(Array(shots.sorted { $0.date > $1.date }.prefix(30)))
        } catch {
            return .failure(error)
        }
    }

    nonisolated static func isMedia(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return FileActions.imageExts.contains(ext) || FileActions.videoExts.contains(ext)
    }

    /// Снимок экрана macOS помечает особым атрибутом. Плюс подстраховка по имени файла.
    nonisolated static func isScreenshot(_ url: URL) -> Bool {
        guard isMedia(url) else { return false }
        if getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0) >= 0 { return true }
        let name = url.lastPathComponent.lowercased()
        return ["снимок экрана", "запись экрана", "screenshot", "screen shot", "screen recording", "cleanshot", "scr-"]
            .contains { name.hasPrefix($0) }
    }

    func menu(for item: ShotItem) -> [MenuAction] {
        [
            MenuAction(title: "Скопировать", symbol: "doc.on.doc") { FileActions.copy([item.url]) },
            MenuAction(title: "Открыть", symbol: "eye") { FileActions.open(item.url) },
            MenuAction(title: "Показать в Finder", symbol: "folder") { FileActions.reveal([item.url]) },
            MenuAction(title: "Положить на полку", symbol: "tray.and.arrow.down") { ShelfStore.shared.add([item.url]) },
            MenuAction(title: "-") {},
            MenuAction(title: "Переместить в Корзину", symbol: "trash") { FileActions.trash(item.url) },
        ]
    }
}

// MARK: - Карточка снимка

struct ShotTile: View {
    let item: ShotItem
    var height: CGFloat = 86
    var width: CGFloat? = nil
    var showCaption = true
    @State private var hover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ThumbView(url: item.url)
                .frame(width: width, height: height)
                .frame(maxWidth: width == nil ? .infinity : width)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .bottomLeading) {
                    if item.isVideo {
                        Image(systemName: "video.fill").font(.system(size: 9))
                            .padding(4).background(Circle().fill(.black.opacity(0.55))).padding(4)
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(hover ? Theme.blue : Theme.stroke, lineWidth: hover ? 2 : 1))
                .scaleEffect(hover ? 1.03 : 1)
                .animation(.easeOut(duration: 0.12), value: hover)
            if showCaption {
                Text(timeAgo(item.date)).font(.caption2).foregroundStyle(Theme.secondary).lineLimit(1)
            }
        }
        .fileDrag(urls: { [item.url] },
                              onClick: { FileActions.copy([item.url]) },
                              onDoubleClick: { FileActions.open(item.url) },
                              onHover: { hover = $0 },
                              menu: { ScreenshotStore.shared.menu(for: item) })
        .help("\(item.url.lastPathComponent)\nПеретащите куда нужно · клик — скопировать · двойной клик — открыть")
    }
}

// MARK: - Вкладка «Скриншоты»

struct ScreenshotsTab: View {
    @ObservedObject var store = ScreenshotStore.shared
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "camera.viewfinder").foregroundStyle(Theme.blue)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Последние снимки экрана").font(.headline)
                    Text("Папка: \(store.folder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))")
                        .font(.caption).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button { NSWorkspace.shared.open(store.folder) } label: { Image(systemName: "folder") }
                    .tip("Открыть папку", .below, align: .trailing)
            }

            if store.accessDenied {
                accessHint
            } else if store.items.isEmpty {
                emptyHint
            } else {
                HStack {
                    DragAllButton(title: "Перетащить последние 3") { store.items.prefix(3).map(\.url) }
                    Spacer()
                    Text("Всего: \(store.items.count)").font(.caption).foregroundStyle(Theme.secondary)
                }
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(store.items.prefix(30)) { ShotTile(item: $0) }
                    }
                    .padding(2)
                }
            }

            Spacer(minLength: 0)
            tips
        }
    }

    var tips: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Перетащите снимок в Claude, браузер или Telegram", systemImage: "hand.draw")
            Label("Клик — скопировать, затем ⌘V. Двойной клик — открыть", systemImage: "cursorarrow.click")
            Label("Правый клик — на полку, в Finder, в Корзину", systemImage: "contextualmenu.and.cursorarrow")
            Label("Снимок появляется через пару секунд. Чтобы сразу, отключите «Показывать плавающую миниатюру» в ⇧⌘5 → Параметры",
                  systemImage: "timer")
        }
        .font(.caption2).foregroundStyle(Theme.secondary)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
    }

    var emptyHint: some View {
        VStack(spacing: 8) {
            Image(systemName: "camera.on.rectangle").font(.system(size: 34)).foregroundStyle(Theme.secondary)
            Text("Снимков пока нет").font(.callout).bold()
            Text("Нажмите ⇧⌘4 или ⇧⌘5, и снимок появится здесь").font(.caption).foregroundStyle(Theme.secondary)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 40)
    }

    var accessHint: some View {
        VStack(spacing: 8) {
            Image(systemName: "lock.shield").font(.system(size: 34)).foregroundStyle(Theme.amber)
            Text("Нет доступа к папке со снимками").font(.callout).bold()
            Text("Разрешите Deckhand доступ к этой папке: Системные настройки → Конфиденциальность и безопасность → Файлы и папки.")
                .font(.caption).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            Button("Открыть настройки") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!)
            }
        }
        .frame(maxWidth: .infinity).padding(.vertical, 30)
    }
}
