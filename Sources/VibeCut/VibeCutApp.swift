import AppKit
import SwiftUI
import VibeCutCore

@main
struct VibeCutApp: App {
    @StateObject private var editor = Editor()
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("VibeCut", id: "editor") {
            EditorView(editor: editor)
                .frame(minWidth: 950, minHeight: 680)
                .navigationTitle((editor.projectURL?.deletingPathExtension().lastPathComponent ?? "VibeCut") + (editor.dirty ? " •" : ""))
                .onAppear { delegate.editor = editor }
        }
        .defaultSize(width: 1240, height: 830)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Новый проект", action: editor.newProject)
                    .keyboardShortcut("n")
                    .disabled(editor.busy != nil)
                Button("Открыть проект…", action: editor.openProject)
                    .keyboardShortcut("o")
                    .disabled(editor.busy != nil)
                Button("Сохранить проект…") { editor.saveProject() }
                    .keyboardShortcut("s")
                Button("Сохранить как…") { editor.saveProject(asNew: true) }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                Divider()
                Button("Экспортировать MP4…") { editor.export(.mp4) }
                    .keyboardShortcut("e")
                    .disabled(editor.project.clips.isEmpty || editor.busy != nil)
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Отменить", action: editor.undo)
                    .keyboardShortcut("z")
                    .disabled(!editor.canUndo)
                Button("Повторить", action: editor.redo)
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!editor.canRedo)
            }
            CommandMenu("Монтаж") {
                Button("Добавить видео…", action: editor.importVideo)
                    .keyboardShortcut("i", modifiers: .command)
                    .disabled(editor.busy != nil)
                Divider()
                Button("Воспроизвести / пауза", action: editor.togglePlayback)
                    .keyboardShortcut(.space, modifiers: [])
                    .disabled(!editor.previewReady)
                Button("Предыдущий кадр") { editor.step(-1) }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    .disabled(editor.project.clips.isEmpty)
                Button("Следующий кадр") { editor.step(1) }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                    .disabled(editor.project.clips.isEmpty)
                Button("Поставить In") { editor.mark(true) }
                    .keyboardShortcut("i", modifiers: [])
                    .disabled(editor.project.clips.isEmpty)
                Button("Поставить Out") { editor.mark(false) }
                    .keyboardShortcut("o", modifiers: [])
                    .disabled(editor.project.clips.isEmpty)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var editor: Editor?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if let icon = Bundle.main.image(forResource: NSImage.Name("VibeCutAppIcon")) {
            NSApp.applicationIconImage = icon
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        editor?.mayQuit() == false ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        editor?.close()
    }
}
