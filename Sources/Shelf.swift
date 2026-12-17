// Полка: временное место для файлов. Бросили сюда, перешли в другое окно, вытащили.
import SwiftUI
import AppKit

@MainActor
final class ShelfStore: ObservableObject {
    static let shared = ShelfStore()

    @Published private(set) var items: [URL] = []

    /// Сюда сохраняются картинки и текст, брошенные не файлом (например, картинка из браузера).
    let dropFolder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Deckhand/Полка", isDirectory: true)
    }()

    private let key = "shelfItems"

    private init() {
        migrateFromHeatWatch()
        let paths = UserDefaults.standard.stringArray(forKey: key) ?? []
        items = paths.map { URL(fileURLWithPath: $0) }
        prune()
    }

    /// Приложение раньше называлось HeatWatch: переносим папку полки и пути к её файлам
    private func migrateFromHeatWatch() {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let oldRoot = base.appendingPathComponent("HeatWatch", isDirectory: true)
        let oldShelf = oldRoot.appendingPathComponent("Полка", isDirectory: true)
        guard fm.fileExists(atPath: oldShelf.path), !fm.fileExists(atPath: dropFolder.path) else { return }
        try? fm.createDirectory(at: dropFolder.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? fm.moveItem(at: oldShelf, to: dropFolder)) != nil else { return }
        try? fm.removeItem(at: oldRoot)   // удалится, только если пуста
        let paths = (UserDefaults.standard.stringArray(forKey: key) ?? []).map {
            $0.hasPrefix(oldShelf.path) ? dropFolder.path + $0.dropFirst(oldShelf.path.count) : $0
        }
        UserDefaults.standard.set(paths, forKey: key)
    }

    private func save() { UserDefaults.standard.set(items.map(\.path), forKey: key) }

    /// Убираем то, чего уже нет на диске
    func prune() {
        let alive = items.filter { FileManager.default.fileExists(atPath: $0.path) }
        if alive != items { items = alive; save() }
    }

    func add(_ urls: [URL]) {
        let new = urls.map(\.standardizedFileURL).filter { u in !items.contains { $0.standardizedFileURL == u } }
        guard !new.isEmpty else { Toast.shared.show("Уже на полке"); return }
        withAnimation(.easeOut(duration: 0.2)) { items.insert(contentsOf: new, at: 0) }
        save()
        Toast.shared.show(new.count == 1 ? "На полке: \(new[0].lastPathComponent)" : "На полку добавлено: \(new.count)")
    }

    func addImage(_ png: Data) {
        if let url = write(png, ext: "png", prefix: "Картинка") { add([url]) }
    }

    func addText(_ text: String) {
        if let url = write(Data(text.utf8), ext: "txt", prefix: "Текст") { add([url]) }
    }

    private func write(_ data: Data, ext: String, prefix: String) -> URL? {
        try? FileManager.default.createDirectory(at: dropFolder, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'в' HH.mm.ss"
        let url = dropFolder.appendingPathComponent("\(prefix) \(f.string(from: Date())).\(ext)")
        do { try data.write(to: url); return url } catch { return nil }
    }

    /// Убрать с полки. Сам файл остаётся на месте (кроме того, что полка создала сама).
    func remove(_ url: URL) {
        withAnimation(.easeOut(duration: 0.2)) { items.removeAll { $0 == url } }
        if url.path.hasPrefix(dropFolder.path) { try? FileManager.default.removeItem(at: url) }
        save()
    }

    func clear() {
        for u in items where u.path.hasPrefix(dropFolder.path) { try? FileManager.default.removeItem(at: u) }
        withAnimation(.easeOut(duration: 0.2)) { items = [] }
        save()
    }

    func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        DropReader.read(providers, files: { self.add($0) }, image: { self.addImage($0) }, text: { self.addText($0) })
    }

    func menu(for url: URL) -> [MenuAction] {
        [
            MenuAction(title: "Скопировать", symbol: "doc.on.doc") { FileActions.copy([url]) },
            MenuAction(title: "Открыть", symbol: "eye") { FileActions.open(url) },
            MenuAction(title: "Показать в Finder", symbol: "folder") { FileActions.reveal([url]) },
            MenuAction(title: "-") {},
            MenuAction(title: "Убрать с полки", symbol: "xmark") { self.remove(url) },
        ]
    }
}

// MARK: - Зона, куда бросать

struct ShelfDropZone: View {
    var compact = false
    @State private var targeted = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: targeted ? "tray.and.arrow.down.fill" : "tray.and.arrow.down")
                .font(compact ? .callout : .title3)
            Text(targeted ? "Отпустите" : (compact ? "Бросьте файлы сюда" : "Перетащите сюда файлы, картинки или текст"))
                .font(compact ? .caption : .callout)
        }
        .foregroundStyle(targeted ? Theme.blue : Theme.secondary)
        .frame(maxWidth: .infinity)
        .frame(height: compact ? 34 : 64)
        .background(RoundedRectangle(cornerRadius: 10).fill(targeted ? Theme.blue.opacity(0.12) : Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(targeted ? Theme.blue : Theme.stroke, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])))
        .animation(.easeOut(duration: 0.15), value: targeted)
        .onDrop(of: [.fileURL, .image, .plainText], isTargeted: $targeted) { ShelfStore.shared.handleDrop($0) }
    }
}

// MARK: - Строка полки

struct ShelfRow: View {
    let url: URL
    @State private var hover = false

    var body: some View {
        HStack(spacing: 10) {
            ThumbView(url: url, contentMode: FileActions.isImage(url) || FileActions.isVideo(url) ? .fill : .fit)
                .frame(width: 34, height: 34)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                Text("\(FileActions.sizeString(url)) · \(url.deletingLastPathComponent().lastPathComponent)")
                    .font(.caption2).foregroundStyle(Theme.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
        }
        .font(.callout)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(hover ? Theme.cardHover : .clear))
        .fileDrag(urls: { [url] },
                              onClick: { FileActions.copy([url]) },
                              onDoubleClick: { FileActions.open(url) },
                              onHover: { hover = $0 },
                              menu: { ShelfStore.shared.menu(for: url) })
        .overlay(alignment: .trailing) {
            if hover {
                HStack(spacing: 8) {
                    RevealButton(url: url, highlighted: true)
                    Button { ShelfStore.shared.remove(url) } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 14))
                    }
                    .buttonStyle(.plain).foregroundStyle(Theme.secondary)
                    .help("Убрать с полки (сам файл останется на месте)")
                }
                .padding(.trailing, 10)
            }
        }
        .help(url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
    }
}

// MARK: - Вкладка «Полка»

struct ShelfTab: View {
    @ObservedObject var store = ShelfStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "tray.full").foregroundStyle(Theme.blue)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Полка").font(.headline)
                    Text("Положите сюда файлы, переключитесь в нужное окно и вытащите их")
                        .font(.caption).foregroundStyle(Theme.secondary)
                }
                Spacer()
            }

            ShelfDropZone()

            if !store.items.isEmpty {
                HStack {
                    DragAllButton(title: "Перетащить все (\(store.items.count))") { store.items }
                    Spacer()
                    Button("Очистить") { store.clear() }.controlSize(.small)
                        .help("Убрать всё с полки. Сами файлы останутся на месте")
                }
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(store.items, id: \.self) { ShelfRow(url: $0) }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
                .onDrop(of: [.fileURL, .image, .plainText], isTargeted: nil) { store.handleDrop($0) }
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "tray").font(.system(size: 30)).foregroundStyle(Theme.secondary)
                    Text("Полка пуста").font(.callout).bold()
                    Text("Например: сделайте пару скриншотов, бросьте сюда нужный файл из Finder, а потом всё разом перетащите в Claude.")
                        .font(.caption).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 30)
            }

            Spacer(minLength: 0)
            Text("Полка хранит ссылки: файлы никуда не переносятся и не удаляются. Картинки и текст, брошенные из браузера, сохраняются в папке приложения и удаляются вместе с полкой.")
                .font(.caption2).foregroundStyle(Theme.secondary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
        }
        .onAppear { store.prune() }
    }
}
