// Накопленное время процессора и советы: что делать, если системный процесс долго грузит Mac.
import SwiftUI
import AppKit

/// «45 с», «12 мин», «16 ч 40 мин», «2 д 3 ч»
func formatDuration(_ seconds: Double) -> String {
    let s = Int(seconds)
    if s < 60 { return "\(s) с" }
    let m = s / 60
    if m < 60 { return "\(m) мин" }
    let h = m / 60
    if h < 48 { return m % 60 == 0 ? "\(h) ч" : "\(h) ч \(m % 60) мин" }
    return h % 24 == 0 ? "\(h / 24) д" : "\(h / 24) д \(h % 24) ч"
}

extension AppUsage {
    /// Много работает не только сейчас, а за всё время с запуска: так выглядят зависшие процессы.
    /// Не меньше 2 часов процессора и в среднем больше четверти ядра за всё время работы.
    var heavyOverTime: Bool { cpuTime >= 7200 && age > 0 && cpuTime / age >= 0.25 }

    var cpuTimeHint: String {
        "Процессорное время с запуска: \(formatDuration(cpuTime))"
            + (age > 0 ? " за \(formatDuration(age)) работы" : "")
            + (heavyOverTime ? ". Это необычно много" : "")
    }
}

struct Advice {
    let text: String
    var command: String? = nil   // команда для Терминала, если перезапуск процесса безопасен
}

/// Советы для системных процессов. Команды есть только там, где macOS сама сразу запустит процесс заново.
private let systemAdvice: [String: Advice] = [
    "BTLEServer": Advice(text: "Если нагрузка держится долго, служба, скорее всего, зависла.\n\n1. Перезагрузите Mac: это самый простой способ.\n2. Или перезапустите службу командой в Терминале. Она попросит пароль, а Bluetooth-устройства могут ненадолго отключиться.",
                         command: "sudo killall BTLEServer"),
    "bluetoothd": Advice(text: "Выключите и включите Bluetooth, если у вас есть проводная мышь или трекпад. Если не помогло, перезагрузите Mac или перезапустите службу командой. Она попросит пароль, а Bluetooth-устройства ненадолго отключатся.",
                         command: "sudo killall bluetoothd"),
    "fileproviderd": Advice(text: "Нагрузка нормальна, пока синхронизируется много файлов. Проверьте, идёт ли загрузка в iCloud Drive, Google Drive или Dropbox.\n\nЕсли синхронизировать нечего, а нагрузка держится часами, перезапустите службу командой. Файлы не пропадут, синхронизация продолжится.",
                            command: "killall fileproviderd"),
    "bird": Advice(text: "Нагрузка нормальна, пока iCloud Drive синхронизирует файлы. Если это длится часами без видимой синхронизации, перезапустите службу командой. Файлы не пропадут.",
                   command: "killall bird"),
    "cloudd": Advice(text: "Обычно это синхронизация iCloud, она закончится сама. Оставьте Mac на зарядке с интернетом. Если за несколько часов ничего не изменилось, перезагрузите Mac."),
    "WindowServer": Advice(text: "Что обычно помогает:\n• закрыть лишние окна и вкладки с видео;\n• поставить обычные обои вместо живых;\n• отключить внешний монитор, если он есть;\n• включить «Уменьшение прозрачности»: Системные настройки → Универсальный доступ → Дисплей.\n\nНе завершайте этот процесс: macOS сразу выйдет из вашей учётной записи, и несохранённое пропадёт."),
    "legacyScreenSaver": Advice(text: "Это заставка или живые обои. Поставьте обычную картинку: Системные настройки → Обои и Системные настройки → Заставка.\n\nЕсли копий процесса много, их можно закрыть командой.",
                                command: "killall legacyScreenSaver"),
    "mediaanalysisd": Advice(text: "Mac разбирает фото и видео. Оставьте его на ночь на зарядке, и работа закончится сама. Завершать процесс нет смысла: он начнёт снова."),
    "photoanalysisd": Advice(text: "Mac разбирает фото. Оставьте его на ночь на зарядке, и работа закончится сама."),
    "backupd": Advice(text: "Идёт резервная копия Time Machine. Дождитесь окончания или пропустите её в меню Time Machine."),
    "softwareupdated": Advice(text: "Mac ищет или готовит обновление. Откройте Системные настройки → Основные → Обновление ПО. Если процесс занят часами, перезагрузите Mac."),
    "logd": Advice(text: "Какая-то программа пишет слишком много сообщений в журнал. Посмотрите, кто ещё в верху списка, и перезапустите эту программу."),
    "coreaudiod": Advice(text: "Закройте программы, которые используют звук или микрофон: звонки, запись, браузер с видео. Если не помогло, перезагрузите Mac."),
]
private let spotlightAdvice = Advice(text: "Spotlight обновляет поиск. После обновления macOS или копирования файлов это может занять несколько часов. Оставьте Mac на зарядке.\n\nЕсли нагрузка держится больше суток, перезагрузите Mac.")

/// Процессы, для которых долгая работа — обычное дело: о них предупреждаем позже
let usuallyBusy: Set<String> = ["mds", "mds_stores", "mdworker", "mdworker_shared", "corespotlightd", "spotlightknowledged",
                                "mediaanalysisd", "photoanalysisd", "backupd", "cloudd", "softwareupdated"]

func advice(for app: AppUsage) -> Advice {
    if let a = systemAdvice[app.name] { return a }
    if app.name.hasPrefix("md") || app.name.lowercased().contains("spotlight") { return spotlightAdvice }
    return Advice(text: "Короткая нагрузка от системных процессов нормальна. Если она держится часами, перезагрузите Mac: это безопасно и обычно помогает.")
}

@MainActor
func showAdvice(_ app: AppUsage) {
    let a = advice(for: app)
    var text = systemSummary(app) + "\n\n" + (app.cpu >= 1 ? String(format: "Сейчас %.0f%% ядра. ", app.cpu) : "") + app.cpuTimeHint + ".\n\n" + a.text
    var buttons: [ConfirmButton] = []
    if let c = a.command {
        text += "\n\n" + c
        buttons.append(ConfirmButton(title: "Скопировать команду") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(c, forType: .string)
            Toast.shared.show("Команда скопирована: вставьте её в Терминал")
        })
    }
    buttons.append(ConfirmButton(title: "Закрыть", role: .cancel))
    ConfirmCenter.shared.ask(app.name, text, icon: app.icon, buttons: buttons)
}
