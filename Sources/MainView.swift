// Главное окно (по клику на значок в строке меню): вкладки + общая нижняя панель.
import SwiftUI
import AppKit

enum MainTab: String, CaseIterable, Identifiable {
    case load, shots, shelf, disk
    var id: String { rawValue }
    var title: String {
        switch self { case .load: return "Нагрузка"; case .shots: return "Скриншоты"; case .shelf: return "Полка"; case .disk: return "Диск" }
    }
    var symbol: String {
        switch self { case .load: return "flame"; case .shots: return "camera.viewfinder"; case .shelf: return "tray.full"; case .disk: return "internaldrive" }
    }
}

/// Какие блоки показывать в плавающем окошке
enum FloatBlocks {
    static let loadKey = "floatLoad", shotsKey = "floatShots", shelfKey = "floatShelf"
}

struct MainView: View {
    let monitor: Monitor
    @ObservedObject var shelf = ShelfStore.shared
    @AppStorage("mainTab") private var tab: MainTab = .load
    @AppStorage(FloatBlocks.loadKey) private var floatLoad = true
    @AppStorage(FloatBlocks.shotsKey) private var floatShots = true
    @AppStorage(FloatBlocks.shelfKey) private var floatShelf = true
    @State private var floating = FloatingController.shared.isVisible

    /// Высота содержимого одинаковая на всех вкладках, чтобы окно не прыгало
    static let contentHeight: CGFloat = 760

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            tabBar

            Group {
                switch tab {
                case .load: LoadTab(monitor: monitor)
                case .shots: ScreenshotsTab()
                case .shelf: ShelfTab()
                case .disk: DiskTab()
                }
            }
            .frame(height: Self.contentHeight, alignment: .top)

            Rectangle().fill(Theme.stroke).frame(height: 1)
            footer
        }
        .padding(14)
        .frame(width: 420)
        .foregroundStyle(Theme.text)
        .background(Theme.background)
        .background(MainWindowProbe())
        .overlay(ConfirmOverlay())
        .overlay(ToastOverlay())
        .preferredColorScheme(.dark)
        .tint(Theme.blue)
        .onAppear {
            floating = FloatingController.shared.isVisible
            FloatingController.shared.onChange = { floating = $0 }
        }
    }

    var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(MainTab.allCases) { t in
                let selected = t == tab
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { tab = t }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: t.symbol)
                        Text(t.title)
                        if t == .shelf, !shelf.items.isEmpty {
                            Text("\(shelf.items.count)").font(.caption2).bold()
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(selected ? Theme.text.opacity(0.2) : Theme.blue.opacity(0.35)))
                        }
                    }
                    .font(.caption.weight(selected ? .semibold : .regular))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Theme.cardHover : .clear))
                    .foregroundStyle(selected ? Theme.text : Theme.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
    }

    var footer: some View {
        HStack(spacing: 8) {
            Toggle(isOn: Binding(get: { floating }, set: { $0 ? FloatingController.shared.show()
                                                              : FloatingController.shared.hide() })) {
                Label("Окошко на экране", systemImage: "rectangle.on.rectangle")
            }
            .toggleStyle(.button)
            .tip("Окошко поверх рабочего стола", align: .leading)

            Menu {
                Toggle("Нагрузка", isOn: $floatLoad)
                Toggle("Скриншоты", isOn: $floatShots)
                Toggle("Полка", isOn: $floatShelf)
            } label: {
                Image(systemName: "square.stack.3d.up")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .tip("Блоки окошка")

            AwakeMenu()
            SettingsMenu()

            Spacer()
            Button {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
            } label: { Image(systemName: "chart.bar.xaxis") }
            .tip("Мониторинг системы", align: .trailing)
            Button("Выйти") { NSApp.terminate(nil) }
        }
        .controlSize(.small)
    }
}
