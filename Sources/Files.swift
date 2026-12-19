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

// MARK: - Подсказка при наведении
//
// Системные подсказки (.help) появляются поздно, а в плавающем окошке не появляются вовсе:
// macOS показывает их только в активном окне. Поэтому рисуем свои.

enum TipPlacement { case above, below, left }
/// Для проверки (--panel-test): подсказка у булавки показывается сама
enum TipTest { nonisolated(unsafe) static var on = false }

struct TipBubble: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(Theme.text)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.cardHover))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.stroke))
            .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
            .padding(8)   // место под тень
    }
}

/// Подсказка живёт в собственном маленьком окне поверх всего:
/// её не обрезают края окна и не перекрывают соседние элементы.
@MainActor
final class TipWindow {
    static let shared = TipWindow()
    private var panel: NSPanel?
    private(set) var owner: UUID?
    private(set) var lastFrame: NSRect = .zero

    func show(_ text: String, near r: NSRect, placement: TipPlacement, align: HorizontalAlignment, owner id: UUID) {
        let host = NSHostingView(rootView: TipBubble(text: text))
        let size = host.fittingSize
        let p = panel ?? makePanel()
        p.contentView = host
        let inset: CGFloat = 8 - 4   // тень даёт 8 pt прозрачного поля, зазор до значка 4 pt
        var x: CGFloat, y: CGFloat
        switch placement {
        case .left:
            x = r.minX - size.width + inset; y = r.midY - size.height / 2
        case .above, .below:
            switch align {
            case .leading: x = r.minX - 8
            case .trailing: x = r.maxX - size.width + 8
            default: x = r.midX - size.width / 2
            }
            y = placement == .above ? r.maxY - inset : r.minY - size.height + inset
        }
        if let vis = (NSScreen.screens.first { $0.frame.intersects(r) } ?? NSScreen.main)?.visibleFrame {
            x = min(max(x, vis.minX), vis.maxX - size.width)
            y = min(max(y, vis.minY), vis.maxY - size.height)
        }
        lastFrame = NSRect(x: x, y: y, width: size.width, height: size.height)
        p.setFrame(lastFrame, display: true)
        p.orderFrontRegardless()
        owner = id
    }

    func hide(owner id: UUID) {
        guard owner == id else { return }
        panel?.orderOut(nil)
        owner = nil
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.level = .popUpMenu
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        p.appearance = NSAppearance(named: .darkAqua)
        panel = p
        return p
    }

    /// Для проверки: снимок окна подсказки
    func capture(to path: String) {
        guard let v = panel?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}

/// Невидимая точка привязки: даёт экранные координаты значка
final class TipAnchorBox { weak var view: NSView? }
private struct TipAnchor: NSViewRepresentable {
    let box: TipAnchorBox
    func makeNSView(context: Context) -> NSView { let v = PassThroughView(); box.view = v; return v }
    func updateNSView(_ v: NSView, context: Context) { box.view = v }
    final class PassThroughView: NSView { override func hitTest(_ p: NSPoint) -> NSView? { nil } }
}

private struct HoverTip: ViewModifier {
    let text: String
    let placement: TipPlacement
    let align: HorizontalAlignment
    var external: Bool? = nil   // если значок сам следит за наведением (AppKit-ручки), берём его состояние
    @State private var id = UUID()
    @State private var box = TipAnchorBox()
    @State private var pending: DispatchWorkItem?

    private func hoverChanged(_ inside: Bool) {
        pending?.cancel()
        if inside {
            let w = DispatchWorkItem { [box, id, text, placement, align] in
                guard let v = box.view, let win = v.window, win.isVisible else { return }
                let r = win.convertToScreen(v.convert(v.bounds, to: nil))
                TipWindow.shared.show(text, near: r, placement: placement, align: align, owner: id)
            }
            pending = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
        } else {
            TipWindow.shared.hide(owner: id)
        }
    }

    func body(content: Content) -> some View {
        content
            .background(TipAnchor(box: box))
            .onHover { if external == nil { hoverChanged($0) } }
            .onChange(of: external ?? false) { if external != nil { hoverChanged($0) } }
            .onAppear { if external == true { hoverChanged(true) } }
            .onDisappear { pending?.cancel(); TipWindow.shared.hide(owner: id) }
    }
}

extension View {
    /// Короткое пояснение, которое всплывает при наведении на значок
    func tip(_ text: String, _ placement: TipPlacement = .above, align: HorizontalAlignment = .center) -> some View {
        modifier(HoverTip(text: text, placement: placement, align: align))
    }
    /// То же, но наведение отслеживает сам значок (например, ручка перетаскивания)
    func tip(_ text: String, _ placement: TipPlacement = .above, align: HorizontalAlignment = .center, hovering: Bool) -> some View {
        modifier(HoverTip(text: text, placement: placement, align: align, external: hovering))
    }
}

// MARK: - Подтверждение внутри окна
//
// Системное окно-предупреждение (NSAlert) забирает фокус, и окно из строки меню
// от этого закрывается. Поэтому в главном окне спрашиваем прямо в нём, поверх содержимого.
// Если главное окно закрыто (например, нажали кнопку в уведомлении), показываем обычный NSAlert.

struct ConfirmButton {
    enum Role { case normal, destructive, cancel }
    let title: String
    var role: Role = .normal
    var action: () -> Void = {}
}

struct ConfirmRequest: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    var icon: NSImage? = nil
    let buttons: [ConfirmButton]
}

@MainActor
final class ConfirmCenter: ObservableObject {
    static let shared = ConfirmCenter()
    @Published var request: ConfirmRequest?
    var mainVisible = false

    func ask(_ title: String, _ message: String, icon: NSImage? = nil, buttons: [ConfirmButton]) {
        let req = ConfirmRequest(title: title, message: message, icon: icon, buttons: buttons)
        if mainVisible {
            withAnimation(.easeOut(duration: 0.15)) { request = req }
            return
        }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        if let icon { alert.icon = icon }
        for b in buttons { alert.addButton(withTitle: b.title) }
        NSApp.activate(ignoringOtherApps: true)
        let i = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if i >= 0 && i < buttons.count { buttons[i].action() }
    }

    func answer(_ b: ConfirmButton) {
        withAnimation(.easeOut(duration: 0.12)) { request = nil }
        b.action()
    }

    func cancel() { withAnimation(.easeOut(duration: 0.12)) { request = nil } }
}

struct ConfirmOverlay: View {
    @ObservedObject var center = ConfirmCenter.shared

    var body: some View {
        ZStack {
            if let r = center.request {
                Color.black.opacity(0.5)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { center.cancel() }
                    .transition(.opacity)
                card(r)
                    .transition(.scale(scale: 0.95).combined(with: .opacity))
            }
        }
        .onAppear { center.mainVisible = true }
        .onDisappear { center.mainVisible = false; center.request = nil }
    }

    private func card(_ r: ConfirmRequest) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                if let icon = r.icon {
                    Image(nsImage: icon).resizable().frame(width: 36, height: 36)
                } else {
                    Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(Theme.amber)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(r.title).font(.headline).foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(r.message).font(.callout).foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // Две кнопки — в ряд, больше — столбиком
            let layout = r.buttons.count > 2
                ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))
            layout {
                ForEach(Array(r.buttons.enumerated()), id: \.offset) { i, b in
                    button(b, isDefault: i == 0)
                }
            }
        }
        .padding(16)
        .frame(width: 340)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.stroke))
        .shadow(color: .black.opacity(0.5), radius: 20, y: 8)
    }

    @ViewBuilder private func button(_ b: ConfirmButton, isDefault: Bool) -> some View {
        let fill: Color = b.role == .destructive ? Theme.red.opacity(0.9)
                        : (b.role == .cancel ? Theme.track : Theme.blue.opacity(0.9))
        let base = Button { center.answer(b) } label: {
            Text(b.title).font(.callout.weight(.semibold))
                .foregroundStyle(b.role == .cancel ? Theme.text : .white)
                .frame(maxWidth: .infinity).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(fill))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        if b.role == .cancel {
            base.keyboardShortcut(.cancelAction)
        } else if isDefault {
            base.keyboardShortcut(.defaultAction)
        } else {
            base
        }
    }
}
