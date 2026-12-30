import SwiftUI

struct SettingsView: View {
    @AppStorage(Appearance.key) private var appearance = Appearance.dark.rawValue

    var body: some View {
        TabView {
            Form {
                Picker("Оформление", selection: $appearance) {
                    ForEach(Appearance.allCases) { Text($0.title).tag($0.rawValue) }
                }
                Text("Монтажные программы обычно тёмные: так проще оценивать яркость и цвет кадра.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            .tabItem { Label("Основные", systemImage: "gearshape") }

            Form {
                Section {
                    ForEach(Feature.allCases) { FeatureToggle(feature: $0) }
                } footer: {
                    Text("Выключенная функция пропадает из интерфейса, но остаётся видна там, где проект её уже использует.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Функции", systemImage: "switch.2") }

            ShortcutList()
                .tabItem { Label("Клавиши", systemImage: "keyboard") }
        }
        .frame(width: 520, height: 470)
        .preferredColorScheme(Appearance(rawValue: appearance)?.scheme)
    }
}

private struct FeatureToggle: View {
    let feature: Feature
    @AppStorage private var enabled: Bool

    init(feature: Feature) {
        self.feature = feature
        _enabled = AppStorage(wrappedValue: feature.defaultValue, feature.key)
    }

    var body: some View {
        Toggle(isOn: $enabled) {
            Text(feature.title)
            Text(feature.detail)
        }
    }
}

struct ShortcutList: View {
    static let groups: [(String, [(String, String)])] = [
        ("Воспроизведение", [
            ("Space", "Воспроизвести / пауза"),
            ("J  K  L", "Назад, стоп, вперёд; повтор ускоряет"),
            ("←  →", "Кадр назад / вперёд"),
            ("⇧←  ⇧→", "10 кадров назад / вперёд"),
            ("↑  ↓", "Предыдущая / следующая склейка"),
            ("Home  End", "В начало / в конец"),
        ]),
        ("Монтаж", [
            ("⌘B", "Разделить по плейхеду"),
            ("⌫", "Удалить выбранное"),
            ("⌘D", "Дублировать"),
            ("I  O", "Начало / конец клипа на текущий кадр"),
            ("⇧C", "Кадрировать клип; Esc или Return — готово"),
            ("N", "Прилипание"),
            ("Esc", "Снять выделение"),
            ("⌘Z  ⇧⌘Z", "Отменить / повторить"),
        ]),
        ("Таймлайн и файлы", [
            ("⌘+  ⌘−", "Увеличить / уменьшить масштаб"),
            ("⇧Z", "Показать весь монтаж"),
            ("⌘I", "Импорт медиа"),
            ("⌘E", "Экспорт"),
            ("⌘S  ⇧⌘S", "Сохранить / сохранить как"),
        ]),
    ]

    var body: some View {
        Form {
            ForEach(Self.groups, id: \.0) { group in
                Section(group.0) {
                    ForEach(group.1, id: \.0) { key, action in
                        LabeledContent(action) {
                            Text(key).font(.body.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
