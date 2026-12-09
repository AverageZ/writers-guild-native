import AppKit
import Foundation
import GuildCore
import GuildPersistence
import WebKit

@MainActor
enum MixedChapterSmoke {
    private static let markerName = "mixed-chapter-smoke.json"
    private static let firstID = "scene-1"
    private static let levelID = "level-south-road"
    private static let nextID = "scene-2"
    private static let firstEdit = "Mixed chapter smoke: this draft survived a blocked switch."
    private static let quitEdit = "Mixed chapter smoke: this edit crossed shutdown."
    private static let exportError = "Mixed chapter smoke: injected export failure"
    private static var started = false

    private struct Checkpoint: Codable {
        let chapter: Chapter
        let firstDraft: Manuscript
        let nextRevision: Int
        let acceptedEvents: [StoryEvent]
    }

    static func checkLibraryDirectory(_ directory: URL) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: directory.path) else { return }
        let entries = try files.contentsOfDirectory(atPath: directory.path)
        try NativeSmoke.require(entries.isEmpty || entries.contains(markerName),
                                "Use a new disposable folder for the first mixed chapter smoke run")
    }

    static func run(model: WorkspaceModel) {
        guard !started else { return }
        started = true
        Task {
            do {
                guard let store = model.store else { throw NativeSmoke.Failure(model.error ?? "No disposable library opened") }
                try NativeSmoke.require(model.quietTime, "Quiet Time is active before opening the editor")
                let marker = store.directory.appendingPathComponent(markerName)
                if FileManager.default.fileExists(atPath: marker.path) {
                    try await verifyReopen(model: model, marker: marker)
                    print("MIXED CHAPTER REOPEN PASS: both drafts, mixed order, and original accepted evidence")
                } else {
                    try await exercise(model: model, directory: store.directory, marker: marker)
                    print("MIXED CHAPTER SMOKE PASS: failed export retained draft and selection; saved Scene → Level → Scene; quitting")
                }
                fflush(stdout)
                NSApplication.shared.terminate(nil)
            } catch {
                print("MIXED CHAPTER SMOKE FAIL: \(error)")
                fflush(stdout)
                exit(1)
            }
        }
    }

    private static func exercise(model: WorkspaceModel, directory: URL, marker: URL) async throws {
        let (window, editorView) = try await editorWindow(sceneID: firstID, model: model)
        guard let chapter = model.chapter, case let .level(level)? = chapter.blocks.dropFirst().first else {
            throw NativeSmoke.Failure("Greyhaven did not open the first mixed chapter")
        }
        try NativeSmoke.require(chapter.blocks.map(\.id) == [firstID, levelID, nextID], "fixture block order")
        try NativeSmoke.require(level.intentNote != nil && level.gameplayReference == nil, "unbound Level fixture has an intent note")
        let originalEvents = model.library.events
        try NativeSmoke.require(originalEvents.contains { $0.id == "event-key" && $0.evidence.label == "Chapter 2 · A key entrusted" },
                                "accepted citation predates the mixed chapter presentation")
        let original = try await model.editor.export()
        try await append(firstEdit, to: editorView)
        let selection = try await model.editor.getSelection()
        let draft = try await model.editor.export()
        try NativeSmoke.require(draft.sceneID == firstID && draft.revision > original.revision && draft.text.contains(firstEdit),
                                "actual contenteditable typing produced a revised draft")

        try await rejectExport(in: editorView) {
            try await choose(levelID, in: window, model: model) { model.error?.contains(exportError) == true }
        }
        try NativeSmoke.require(model.blockID == firstID && model.route == "writing" && editorView.window === window,
                                "failed flush left the original Scene selected and its native editor attached")
        model.error = nil
        try await NativeSmoke.wait("save error alert dismissed") { window.attachedSheet == nil }
        let retained = try await model.editor.export()
        let retainedSelection = try await model.editor.getSelection()
        try NativeSmoke.require(retained == draft && retainedSelection == selection, "failed flush retained exact editor draft and caret")

        try await choose(levelID, in: window, model: model) { model.blockID == levelID }
        try NativeSmoke.require(model.level == level && model.chapter?.id == chapter.id && model.manuscript == nil,
                                "selected Level exposes chapter, title, story time, intent and unbound reference, but no prose")
        model.quietTime = false
        let reviewRuns = model.library.reviewRuns.count
        model.review(deliberate: true)
        try NativeSmoke.require(!model.reviewing && model.library.reviewRuns.count == reviewRuns && model.observations.isEmpty,
                                "the Level cannot start a Scene review or show its observations")
        try await NativeSmoke.wait("editor detached from visible Level window") {
            window.isVisible && NativeSmoke.findWebView(in: window) == nil && editorView.window == nil
        }
        try capture(window, to: directory.appendingPathComponent("mixed-chapter-level.png"))
        model.quietTime = true

        try await choose(nextID, in: window, model: model) { model.sceneID == nextID }
        let (_, nextEditorView) = try await editorWindow(sceneID: nextID, model: model)
        let nextDraft = try await model.editor.export()
        try NativeSmoke.require(nextDraft.sceneID == nextID && nextDraft.text.contains("Mara gave the brass key to Elise.")
                                && !nextDraft.text.contains(firstEdit), "next Scene restores its own editable prose")
        let disk = try LibraryStore(directory: directory).load()
        try NativeSmoke.require(disk.manuscripts.first { $0.sceneID == firstID } == draft,
                                "successful switch persisted the first revision through the real store")
        try NativeSmoke.require(disk.events == originalEvents, "Scene and Level navigation did not rewrite accepted events or citations")
        let checkpoint = Checkpoint(chapter: chapter, firstDraft: draft, nextRevision: nextDraft.revision, acceptedEvents: originalEvents)
        try await append(quitEdit, to: nextEditorView)
        try JSONEncoder().encode(checkpoint).write(to: marker, options: .atomic)
        // The caller terminates through the app delegate immediately after this input. A second process checks its saved revision.
    }

    private static func verifyReopen(model: WorkspaceModel, marker: URL) async throws {
        let checkpoint = try JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: marker))
        try NativeSmoke.require(model.library.chapters(for: checkpoint.chapter.storyID).first == checkpoint.chapter,
                                "the mixed chapter's block order and Level data survived reopening")
        try NativeSmoke.require(model.library.events == checkpoint.acceptedEvents, "reopening preserved the original accepted events and citations")
        let (window, _) = try await editorWindow(sceneID: firstID, model: model)
        let first = try await model.editor.export()
        try NativeSmoke.require(first == checkpoint.firstDraft && first.text.contains(firstEdit), "reopened first Scene in the real editor")
        try await choose(nextID, in: window, model: model) { model.sceneID == nextID }
        let next = try await model.editor.export()
        try NativeSmoke.require(next.sceneID == nextID && next.revision > checkpoint.nextRevision && next.text.contains(quitEdit),
                                "the second process loaded the edit made immediately before quit")
    }

    private static func editorWindow(sceneID: ID, model: WorkspaceModel) async throws -> (NSWindow, WKWebView) {
        try await NativeSmoke.wait("editor for \(sceneID) in native window") {
            model.sceneID == sceneID && model.editor.isLoaded && model.editor.loadedSceneID == sceneID
                && NativeSmoke.findWebView()?.window?.isVisible == true
        }
        guard let view = NativeSmoke.findWebView(), let window = view.window else { throw NativeSmoke.Failure("Editor lost its native window") }
        return (window, view)
    }

    private static func append(_ text: String, to view: WKWebView) async throws {
        let inserted = try await view.callAsyncJavaScript("""
            const editor = document.querySelector('[contenteditable=true]');
            editor.focus();
            const range = document.createRange();
            range.selectNodeContents(editor);
            range.collapse(false);
            const selection = window.getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
            return document.execCommand('insertText', false, ' ' + text);
            """, arguments: ["text": text], in: nil, contentWorld: .page) as? Bool
        try NativeSmoke.require(inserted == true, "real WKWebView editing input accepted")
    }

    private static func rejectExport(in view: WKWebView, action: () async throws -> Void) async throws {
        _ = try await view.callAsyncJavaScript("""
            const original = window.guildEditor.dispatch;
            window.restoreMixedSmokeDispatch = () => { window.guildEditor.dispatch = original; delete window.restoreMixedSmokeDispatch; };
            window.guildEditor.dispatch = function(envelope) {
                if (envelope.method === 'export') return { version: 1, id: envelope.id, ok: false, error };
                return original.call(this, envelope);
            };
            """, arguments: ["error": exportError], in: nil, contentWorld: .page)
        do {
            try await action()
        } catch {
            _ = try await view.evaluateJavaScript("window.restoreMixedSmokeDispatch()")
            throw error
        }
        _ = try await view.evaluateJavaScript("window.restoreMixedSmokeDispatch()")
    }

    private static func choose(_ id: ID, in window: NSWindow, model: WorkspaceModel, completed: () -> Bool) async throws {
        if let button = accessibleElement("manuscript-block-\(id)", in: window) as? any NSAccessibilityButton,
           button.accessibilityPerformPress() {
            print("MIXED CHAPTER NATIVE CONTROL: \(id)")
        } else {
            // Some SwiftUI builds do not vend local accessibility objects until an assistive client connects.
            print("MIXED CHAPTER NATIVE ACTION: \(id) (local accessibility button unavailable)")
            await model.switchBlock(id)
        }
        try await NativeSmoke.wait("selection attempt for \(id)") { !model.switching && completed() }
    }

    private static func accessibleElement(_ identifier: String, in window: NSWindow) -> NSObject? {
        let identifierGetter = NSSelectorFromString("accessibilityIdentifier")
        let childrenGetter = NSSelectorFromString("accessibilityChildren")
        var visited: Set<ObjectIdentifier> = []
        func find(_ element: NSObject) -> NSObject? {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return nil }
            if element.responds(to: identifierGetter),
               element.perform(identifierGetter)?.takeUnretainedValue() as? String == identifier { return element }
            guard element.responds(to: childrenGetter),
                  let children = element.perform(childrenGetter)?.takeUnretainedValue() as? [NSObject] else { return nil }
            for child in children {
                if let match = find(child) { return match }
            }
            return nil
        }
        return find(window)
    }

    private static func capture(_ window: NSWindow, to url: URL) throws {
        guard let content = window.contentView else { throw NativeSmoke.Failure("No native content view to capture for the Level") }
        content.displayIfNeeded()
        guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
            throw NativeSmoke.Failure("Could not capture the native Level view")
        }
        content.cacheDisplay(in: content.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw NativeSmoke.Failure("Could not encode the Level snapshot") }
        try png.write(to: url)
    }
}
