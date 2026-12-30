import AppKit
import SwiftUI
import VibeCutCore

@main
struct VibeCutApp: App {
    @StateObject private var editor = Editor()
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @AppStorage(Appearance.key) private var appearance = Appearance.dark.rawValue

    init() { Feature.registerDefaults() }

    var body: some Scene {
        Window("VibeCut", id: "editor") {
            EditorView(editor: editor)
                .frame(minWidth: 1000, minHeight: 700)
                .navigationTitle((editor.projectURL?.deletingPathExtension().deletingPathExtension().lastPathComponent ?? "VibeCut")
                    + (editor.dirty ? " •" : ""))
                .preferredColorScheme(Appearance(rawValue: appearance)?.scheme)
                .onAppear {
                    delegate.editor = editor
                    DispatchQueue.main.async { editor.offerRecovery() }
                }
        }
        .defaultSize(width: 1360, height: 880)
        .commands { commands }

        Settings { SettingsView() }
    }

    @CommandsBuilder
    private var commands: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Новый проект", action: editor.newProject)
                .keyboardShortcut("n")
                .disabled(editor.busy != nil)
            Button("Открыть проект…", action: editor.openProject)
                .keyboardShortcut("o")
                .disabled(editor.busy != nil)
            Divider()
            Button("Импорт медиа…", action: editor.importMedia)
                .keyboardShortcut("i")
                .disabled(editor.busy != nil)
            Button("Наложить аудио…") { editor.importAudio(replace: false) }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(editor.busy != nil)
            Button("Заменить звук проекта…") { editor.importAudio(replace: true) }
                .disabled(editor.busy != nil)
        }
        CommandGroup(replacing: .saveItem) {
            Button("Сохранить проект") { editor.saveProject() }
                .keyboardShortcut("s")
            Button("Сохранить как…") { editor.saveProject(asNew: true) }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            Divider()
            Button("Экспорт…") { editor.sheet = .export }
                .keyboardShortcut("e")
                .disabled(editor.project.clips.isEmpty || !editor.canEdit)
        }
        CommandGroup(replacing: .undoRedo) {
            Button("Отменить", action: editor.undo)
                .keyboardShortcut("z")
                .disabled(!editor.canUndo || !editor.canEdit)
            Button("Повторить", action: editor.redo)
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!editor.canRedo || !editor.canEdit)
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Удалить выбранное", action: editor.deleteSelection)
                .keyboardShortcut(.delete, modifiers: [])
                .disabled(!editor.hasSelection || !editor.canEdit)
            Button("Дублировать", action: editor.duplicateSelection)
                .keyboardShortcut("d")
                .disabled(!editor.hasSelection || !editor.canEdit)
            Button("Снять выделение", action: editor.deselect)
                .disabled(!editor.hasSelection)
        }
        CommandMenu("Монтаж") {
            Button("Разделить по плейхеду", action: editor.split)
                .keyboardShortcut("b")
                .disabled(editor.project.clips.isEmpty || !editor.canEdit)
            Button("Начало клипа на текущий кадр") { editor.mark(true) }
                .keyboardShortcut("i", modifiers: [])
                .disabled(editor.project.clips.isEmpty || !editor.canEdit)
            Button("Конец клипа на текущем кадре") { editor.mark(false) }
                .keyboardShortcut("o", modifiers: [])
                .disabled(editor.project.clips.isEmpty || !editor.canEdit)
            Button(editor.cropping ? "Завершить кадрирование" : "Кадрировать клип") {
                editor.cropping ? editor.endCrop() : editor.beginCrop()
            }
            .keyboardShortcut("c", modifiers: .shift)
            .disabled(editor.project.clips.isEmpty || !editor.canEdit)
            Divider()
            Toggle("Прилипание", isOn: $editor.snapping)
                .keyboardShortcut("n", modifiers: [])
                .disabled(!editor.canNavigate)
            Divider()
            Button("Увеличить масштаб") { editor.zoom(by: 1.5) }
                .keyboardShortcut("=")
            Button("Уменьшить масштаб") { editor.zoom(by: 1 / 1.5) }
                .keyboardShortcut("-")
            Button("Показать весь монтаж") { editor.zoom = 1 }
                .keyboardShortcut("z", modifiers: .shift)
                .disabled(!editor.canNavigate)
        }
        CommandMenu("Воспроизведение") {
            Button("Воспроизвести / пауза", action: editor.togglePlayback)
                .keyboardShortcut(.space, modifiers: [])
                .disabled(!editor.previewReady || !editor.canNavigate)
            Button("Назад") { editor.shuttle(-1) }
                .keyboardShortcut("j", modifiers: [])
                .disabled(!editor.previewReady || !editor.canNavigate)
            Button("Стоп") { editor.shuttle(0) }
                .keyboardShortcut("k", modifiers: [])
                .disabled(!editor.previewReady || !editor.canNavigate)
            Button("Вперёд") { editor.shuttle(1) }
                .keyboardShortcut("l", modifiers: [])
                .disabled(!editor.previewReady || !editor.canNavigate)
            Divider()
            Group {
                Button("Предыдущий кадр") { editor.step(-1) }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                Button("Следующий кадр") { editor.step(1) }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                Button("На 10 кадров назад") { editor.step(-10) }
                    .keyboardShortcut(.leftArrow, modifiers: .shift)
                Button("На 10 кадров вперёд") { editor.step(10) }
                    .keyboardShortcut(.rightArrow, modifiers: .shift)
                Button("Предыдущая склейка") { editor.jumpToEdit(-1) }
                    .keyboardShortcut(.upArrow, modifiers: [])
                Button("Следующая склейка") { editor.jumpToEdit(1) }
                    .keyboardShortcut(.downArrow, modifiers: [])
                Button("В начало") { editor.seekToEnd(false) }
                    .keyboardShortcut(.home, modifiers: [])
                Button("В конец") { editor.seekToEnd(true) }
                    .keyboardShortcut(.end, modifiers: [])
            }
            .disabled(editor.project.clips.isEmpty || !editor.canNavigate)
            Divider()
            Picker("Превью", selection: Binding(get: { editor.previewMode }, set: editor.usePreview)) {
                ForEach(Editor.PreviewMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .disabled(editor.project.clips.isEmpty)
        }
        CommandGroup(replacing: .help) {
            Button("Сочетания клавиш") { NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var editor: Editor?
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if let icon = Bundle.main.image(forResource: NSImage.Name("VibeCutAppIcon")) {
            NSApp.applicationIconImage = icon
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) == true } ? nil : event
        }
        debugSheet()
    }

    // TEMP-DEBUG-HOOK
    private func debugSheet() {
        guard let files = ProcessInfo.processInfo.environment["VIBECUT_IMPORT"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            self.editor?.importFiles(files.split(separator: ":").map { URL(fileURLWithPath: String($0)) }, kind: .auto)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.editor?.sheet = .export }
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 9) {
            guard let root = self.editor?.window?.attachedSheet?.contentView?.superview else { exit(1) }
            for case let scroll as NSScrollView in views(root) { scroll.documentView?.scroll(NSPoint(x: 0, y: 5000)) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 11) {
            guard let root = self.editor?.window?.attachedSheet?.contentView?.superview,
                  let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { exit(1) }
            root.cacheDisplay(in: root.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/vc/mono.png"))
            exit(0)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        editor?.mayQuit() == false ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        editor?.close()
    }

    /// Editing keys work by physical position, so J/K/L and I/O also work in the Russian layout.
    /// Inside a text field the same keys type text instead of reaching the menu.
    /// Returns true when the key was used.
    private func handle(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        // Any text field, including those in sheets and Settings, gets its keys before the menu does.
        if let text = event.window?.firstResponder as? NSTextView {
            // Return, Escape and Tab keep their usual meaning for fields and default buttons.
            guard !modifiers.contains(.command), !modifiers.contains(.control), ![36, 76, 53, 48].contains(event.keyCode) else { return false }
            text.keyDown(with: event)
            return true
        }
        guard let editor, let window = editor.window, event.window === window, window.attachedSheet == nil,
              editor.canNavigate else { return false }
        guard !modifiers.contains(.command), !modifiers.contains(.control), !modifiers.contains(.option) else { return false }
        let shift = modifiers.contains(.shift)
        let ready = !editor.project.clips.isEmpty
        switch (event.keyCode, shift) {
        case (49, false): editor.togglePlayback()
        case (38, false): editor.shuttle(-1)
        case (40, false): editor.shuttle(0)
        case (37, false): editor.shuttle(1)
        case (123, _) where ready: editor.step(shift ? -10 : -1)
        case (124, _) where ready: editor.step(shift ? 10 : 1)
        case (126, false) where ready: editor.jumpToEdit(-1)
        case (125, false) where ready: editor.jumpToEdit(1)
        case (115, false) where ready: editor.seekToEnd(false)
        case (119, false) where ready: editor.seekToEnd(true)
        case (34, false) where ready && editor.canEdit: editor.mark(true)
        case (31, false) where ready && editor.canEdit: editor.mark(false)
        case (51, false) where editor.canEdit, (117, false) where editor.canEdit: editor.deleteSelection()
        case (45, false): editor.snapping.toggle()
        case (6, true): editor.zoom = 1
        case (8, true) where ready && editor.canEdit: editor.cropping ? editor.endCrop() : editor.beginCrop()
        case (53, false): editor.cropping ? editor.endCrop() : editor.deselect()
        default: return false
        }
        return true
    }
}
