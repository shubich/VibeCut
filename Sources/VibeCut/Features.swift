import SwiftUI

/// Optional tools that most edits don't need. Each one can be switched on in Settings.
/// A hidden control still shows up while the project uses it, so nothing affects the output unseen.
enum Feature: String, CaseIterable, Identifiable {
    case stabilization, logo, advancedEncoding, remux, history

    var id: String { rawValue }
    var key: String { "feature." + rawValue }

    var title: String {
        switch self {
        case .stabilization: "Стабилизация видео"
        case .logo: "Логотип поверх видео"
        case .advancedEncoding: "Расширенное кодирование"
        case .remux: "Удаление дорожек из исходника"
        case .history: "Журнал операций"
        }
    }

    var detail: String {
        switch self {
        case .stabilization: "Deshake и VidStab в инспекторе клипа. Медленно; для VidStab нужна сборка FFmpeg с libvidstab."
        case .logo: "PNG-водяной знак в углу кадра. Настраивается в инспекторе проекта."
        case .advancedEncoding: "Режим без потерь, два прохода с целевым размером, ручной CRF и выбор алгоритма масштабирования."
        case .remux: "Копия исходника в MKV без лишних аудиодорожек и без перекодирования. Монтаж не применяется."
        case .history: "Список всех правок с датой и временем. Хранится в файле проекта."
        }
    }

    var defaultValue: Bool {
        switch self {
        case .stabilization, .logo: true
        case .advancedEncoding, .remux, .history: false
        }
    }

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: Dictionary(uniqueKeysWithValues: allCases.map { ($0.key, $0.defaultValue) }))
    }
}

enum Appearance: String, CaseIterable, Identifiable {
    case dark, system

    static let key = "appearance"
    var id: String { rawValue }
    var title: String { self == .dark ? "Тёмное" : "Как в системе" }
    var scheme: ColorScheme? { self == .dark ? .dark : nil }
}
