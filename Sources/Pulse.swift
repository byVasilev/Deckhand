// Обновления интерфейса: рисуем только то, что сейчас видно на экране.
import SwiftUI
import AppKit

/// «Пульс» главного окна. macOS не уничтожает окно из строки меню, а только прячет его,
/// и подписанное на Monitor содержимое продолжало бы перерисовываться часами.
/// Поэтому вкладка «Нагрузка» подписана на этот объект, а он молчит, пока окно закрыто.
@MainActor
final class MainPulse: ObservableObject {
    static let shared = MainPulse()
    @Published private(set) var count = 0
    weak var window: NSWindow?
    /// Вызывается, когда окно показали: пора получить свежие данные
    var onOpen: (() -> Void)?
    private(set) var openedAt = Date.distantPast
    private var wasVisible = false

    var visible: Bool { window?.isVisible ?? false }

    func beat() {
        if visible { count &+= 1 }
    }

    func windowChanged() {
        let now = visible
        defer { wasVisible = now }
        guard now, !wasVisible else { return }
        openedAt = Date()
        beat()        // сразу показываем последние известные цифры
        onOpen?()
    }
}

/// Невидимый элемент, который сообщает пульсу, в каком окне живёт главное содержимое
struct MainWindowProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ProbeView() }
    func updateNSView(_ v: NSView, context: Context) {}

    final class ProbeView: NSView {
        private var tokens: [NSObjectProtocol] = []
        override func hitTest(_ p: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens = []
            guard let w = window else { return }
            MainPulse.shared.window = w
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
                         NSWindow.didResignKeyNotification] {
                tokens.append(NotificationCenter.default.addObserver(forName: name, object: w, queue: .main) { _ in
                    // На следующем шаге: в момент уведомления окно может ещё не успеть спрятаться
                    DispatchQueue.main.async { MainPulse.shared.windowChanged() }
                })
            }
            DispatchQueue.main.async { MainPulse.shared.windowChanged() }
        }
    }
}

/// То, что показано в строке меню. Публикуется, только если текст или значок действительно изменились.
@MainActor
final class MenuState: ObservableObject {
    static let shared = MenuState()
    struct Content: Equatable { var symbol = "thermometer.medium"; var temp: String?; var top: String? }
    @Published private(set) var content = Content()
    func update(_ c: Content) { if c != content { content = c } }
}

/// Переключатель из нескольких вариантов.
/// Стандартный Picker(.segmented) при каждой перерисовке оставляет в памяти служебные объекты
/// и потом перебирает их все: за двое суток это дошло до 30–50% процессора.
struct Segmented<T: Hashable>: View {
    let options: [T]
    let title: (T) -> String
    @Binding var selection: T

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { o in
                let selected = o == selection
                Button { selection = o } label: {
                    Text(title(o))
                        .font(.callout.weight(selected ? .semibold : .regular))
                        .lineLimit(1)
                        .foregroundStyle(selected ? Theme.text : Theme.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4).padding(.horizontal, 8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Theme.selected : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.card))
    }
}
