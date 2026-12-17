// Общие инструменты для файлов: перетаскивание, клики, меню, миниатюры, всплывающие подсказки.
import SwiftUI
import AppKit
import QuickLookThumbnailing
import UniformTypeIdentifiers

// MARK: - Действия с файлами

@MainActor
enum FileActions {
    nonisolated static let imageExts: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "tif", "gif", "webp", "bmp"]
    nonisolated static let videoExts: Set<String> = ["mov", "mp4", "m4v"]

    nonisolated static func isImage(_ url: URL) -> Bool { imageExts.contains(url.pathExtension.lowercased()) }
    nonisolated static func isVideo(_ url: URL) -> Bool { videoExts.contains(url.pathExtension.lowercased()) }

    /// Копирует файл в буфер. Для картинок кладёт ещё и само изображение,
    /// чтобы ⌘V вставлял картинку даже туда, где файлы не принимаются.
    static func copy(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        var items: [NSPasteboardItem] = []
        for url in urls {
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            if urls.count == 1, isImage(url) {
                if url.pathExtension.lowercased() == "png", let data = try? Data(contentsOf: url) {
                    item.setData(data, forType: .png)
                } else if let img = NSImage(contentsOf: url), let tiff = img.tiffRepresentation {
                    item.setData(tiff, forType: .tiff)
                }
            }
            items.append(item)
        }
        pb.writeObjects(items)
        Toast.shared.show(urls.count == 1 ? "Скопировано: можно вставить через ⌘V" : "Скопировано файлов: \(urls.count)")
    }

    static func reveal(_ urls: [URL]) { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    static func open(_ url: URL) { NSWorkspace.shared.open(url) }

    /// В Корзину, не навсегда: всегда можно вернуть.
    static func trash(_ url: URL) {
        NSWorkspace.shared.recycle([url]) { _, error in
            DispatchQueue.main.async {
                Toast.shared.show(error == nil ? "Перемещено в Корзину" : "Не удалось переместить в Корзину")
            }
        }
    }

    static func sizeString(_ url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }
}

func timeAgo(_ date: Date) -> String {
    let s = Date().timeIntervalSince(date)
    if s < 60 { return "только что" }
    let f = RelativeDateTimeFormatter()
    f.locale = Locale(identifier: "ru_RU")
    f.unitsStyle = .short
    return f.localizedString(for: date, relativeTo: Date())
}

// MARK: - Всплывающая подсказка («Скопировано»)

@MainActor
final class Toast: ObservableObject {
    static let shared = Toast()
    @Published var message: String?
    private var token = 0

    func show(_ text: String) {
        token += 1
        let t = token
        withAnimation(.easeOut(duration: 0.2)) { message = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            guard let self, self.token == t else { return }
            withAnimation(.easeIn(duration: 0.3)) { self.message = nil }
        }
    }
}

struct ToastOverlay: View {
    @ObservedObject var toast = Toast.shared
    var body: some View {
        VStack {
            Spacer()
            if let m = toast.message {
                Label(m, systemImage: "checkmark.circle.fill")
                    .font(.caption).bold()
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Capsule().fill(Theme.cardHover))
                    .overlay(Capsule().strokeBorder(Theme.stroke))
                    .foregroundStyle(Theme.text)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .padding(.bottom, 8)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Миниатюры (Quick Look)

@MainActor
final class Thumbs {
    static let shared = Thumbs()
    private let cache = NSCache<NSString, NSImage>()

    func cached(_ url: URL) -> NSImage? { cache.object(forKey: url.path as NSString) }

    func thumbnail(_ url: URL, side: CGFloat = 240) async -> NSImage {
        if let c = cached(url) { return c }
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side),
                                               scale: 2, representationTypes: .thumbnail)
        let img: NSImage
        if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) {
            img = rep.nsImage
        } else {
            img = NSWorkspace.shared.icon(forFile: url.path)
        }
        cache.setObject(img, forKey: url.path as NSString)
        return img
    }

    func forget(_ url: URL) { cache.removeObject(forKey: url.path as NSString) }
}

struct ThumbView: View {
    let url: URL
    var contentMode: ContentMode = .fill
    @State private var image: NSImage?

    var body: some View {
        // Основа — «пустой» прямоугольник: миниатюра занимает ровно предложенное место
        // и не навязывает раскладке размер картинки в пикселях.
        Rectangle().fill(Theme.card)
            .overlay {
                if let image {
                    // Очень длинные или узкие снимки показываем целиком, иначе видна только середина
                    let ratio = image.size.width / max(1, image.size.height)
                    let mode: ContentMode = (ratio > 2.6 || ratio < 0.4) ? .fit : contentMode
                    Image(nsImage: image).resizable().aspectRatio(contentMode: mode)
                } else {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().scaledToFit().padding(10)
                }
            }
            .clipped()
            .task(id: url) { image = await Thumbs.shared.thumbnail(url) }
    }
}

// MARK: - Перетаскивание и клики (AppKit: надёжно работает и в плавающем окне)

struct MenuAction {
    let title: String
    var symbol: String? = nil
    let run: () -> Void
}

/// Прозрачная область поверх SwiftUI-вида: перетаскивание файлов (одного или нескольких),
/// клик, двойной клик, наведение и меню по правому клику.
struct FileDragArea: NSViewRepresentable {
    var urls: () -> [URL]
    var onClick: (() -> Void)? = nil
    var onDoubleClick: (() -> Void)? = nil
    var onHover: ((Bool) -> Void)? = nil
    var menu: (() -> [MenuAction])? = nil

    func makeNSView(context: Context) -> FileDragNSView { let v = FileDragNSView(); apply(v); return v }
    func updateNSView(_ v: FileDragNSView, context: Context) { apply(v) }
    private func apply(_ v: FileDragNSView) {
        v.urls = urls; v.onClick = onClick; v.onDoubleClick = onDoubleClick
        v.onHover = onHover; v.menuActions = menu
    }
}

private final class ClosureMenuItem: NSMenuItem {
    private var handler: () -> Void = {}
    convenience init(_ action: MenuAction) {
        self.init(title: action.title, action: #selector(run), keyEquivalent: "")
        handler = action.run
        target = self
        if let s = action.symbol { image = NSImage(systemSymbolName: s, accessibilityDescription: nil) }
    }
    @objc private func run() { handler() }
}

final class FileDragNSView: NSView, NSDraggingSource {
    var urls: () -> [URL] = { [] }
    var onClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var onHover: ((Bool) -> Void)?
    var menuActions: (() -> [MenuAction])?

    private var downEvent: NSEvent?
    private var dragged = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// Плавающее окошко двигается за фон. Здесь запрещаем: нажатие должно достаться файлу, а не окну
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }

    override func mouseDown(with event: NSEvent) {
        dragged = false
        downEvent = event
        if event.clickCount == 2 { onDoubleClick?(); downEvent = nil }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down = downEvent, !dragged else { return }
        let a = down.locationInWindow, b = event.locationInWindow
        guard hypot(a.x - b.x, a.y - b.y) > 3 else { return }
        let list = urls().filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !list.isEmpty else { return }
        dragged = true
        let start = convert(a, from: nil)
        let items: [NSDraggingItem] = list.prefix(20).enumerated().map { i, url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let img = Thumbs.shared.cached(url) ?? NSWorkspace.shared.icon(forFile: url.path)
            let side: CGFloat = 72
            item.setDraggingFrame(NSRect(x: start.x - side / 2 + CGFloat(i) * 10, y: start.y - side / 2 - CGFloat(i) * 10,
                                         width: side, height: side), contents: img)
            return item
        }
        let session = beginDraggingSession(with: items, event: down, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .pile
    }

    override func mouseUp(with event: NSEvent) {
        if !dragged, downEvent != nil, event.clickCount <= 1 { onClick?() }
        downEvent = nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let actions = menuActions?(), !actions.isEmpty else { return nil }
        let m = NSMenu()
        for a in actions {
            if a.title == "-" { m.addItem(.separator()) } else { m.addItem(ClosureMenuItem(a)) }
        }
        return m
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .generic] : [.copy, .generic, .link]
    }
}

/// В режиме снимка (--snapshot) AppKit-области не рисуем: рендер SwiftUI их не умеет.
enum Snapshot { nonisolated(unsafe) static var on = false }

extension View {
    func fileDrag(urls: @escaping () -> [URL], onClick: (() -> Void)? = nil, onDoubleClick: (() -> Void)? = nil,
                  onHover: ((Bool) -> Void)? = nil, menu: (() -> [MenuAction])? = nil) -> some View {
        overlay(Group {
            if !Snapshot.on {
                FileDragArea(urls: urls, onClick: onClick, onDoubleClick: onDoubleClick, onHover: onHover, menu: menu)
            }
        })
    }
}

/// Кнопка «перетащить все»: тянете её, и уезжают все файлы разом.
struct DragAllButton: View {
    let title: String
    let urls: () -> [URL]
    @State private var hover = false
    var body: some View {
        Label(title, systemImage: "hand.draw")
            .font(.caption).bold()
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(hover ? Theme.cardHover : Theme.card))
            .overlay(Capsule().strokeBorder(Theme.stroke))
            .fileDrag(urls: urls, onClick: { FileActions.copy(urls()) }, onHover: { hover = $0 })
            .help("Потяните, чтобы перетащить все файлы сразу. Клик копирует их в буфер")
    }
}

// MARK: - Приём перетаскиваемого (для полки)

enum DropReader {
    /// Достаёт из перетаскивания файлы, картинки (например, из браузера) и текст.
    static func read(_ providers: [NSItemProvider], files: @escaping ([URL]) -> Void,
                     image: @escaping (Data) -> Void, text: @escaping (String) -> Void) -> Bool {
        var handled = false
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { DispatchQueue.main.async { files([url]) } }
                }
            } else if p.canLoadObject(ofClass: NSImage.self) {
                handled = true
                _ = p.loadObject(ofClass: NSImage.self) { obj, _ in
                    guard let img = obj as? NSImage, let tiff = img.tiffRepresentation,
                          let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
                    DispatchQueue.main.async { image(png) }
                }
            } else if p.canLoadObject(ofClass: NSString.self) {
                handled = true
                _ = p.loadObject(ofClass: NSString.self) { obj, _ in
                    if let s = obj as? String, !s.isEmpty { DispatchQueue.main.async { text(s) } }
                }
            }
        }
        return handled
    }
}
