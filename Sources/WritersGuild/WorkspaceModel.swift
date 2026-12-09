import AppKit
import Combine
import Foundation
import GuildCore
import GuildPersistence
import GuildAI
import EditorHost

@MainActor
final class WorkspaceModel: ObservableObject {
    @Published var library = Library()
    @Published var worldID: ID?
    @Published private(set) var blockID: ID?
    @Published var route = "writing"
    @Published var selectedObservationID: ID?
    @Published var selectedLoreID: ID?
    @Published var evidence: EvidenceReference?
    @Published var error: String? {
        didSet {
            if let error, CommandLine.arguments.contains("--smoke-test") { print("NATIVE APP ERROR: \(error)") }
        }
    }
    @Published var status = "Opening library…"
    @Published var quietTime = false { didSet { cancelReviews(); refreshAnnotations(); if !quietTime { review(deliberate: false) } } }
    @Published var reviewing = false
    @Published var switching = false
    @Published private(set) var editor = EditorController()
    let provider = AppleModelProvider()
    let coordinator = ReviewCoordinator()
    private(set) var store: LibraryStore?
    private var saveTask: Task<Void, Never>?

    var world: World? { library.worlds.first { $0.id == worldID } }
    var scene: Scene? {
        guard let blockID else { return nil }
        return library.scenes.first { $0.id == blockID }
    }
    var sceneID: ID? { scene?.id }
    var chapter: Chapter? { blockID.flatMap { library.chapter(containing: $0) } }
    var level: Level? {
        guard case let .level(level)? = chapter?.blocks.first(where: { $0.id == blockID }) else { return nil }
        return level
    }
    var story: Story? {
        guard let chapter else { return nil }
        return library.stories.first { $0.id == chapter.storyID }
    }
    var manuscript: Manuscript? {
        guard let blockID else { return nil }
        return library.manuscripts.first { $0.sceneID == blockID }
    }
    var observations: [AgentObservation] {
        guard let sceneID else { return [] }
        return library.observations.filter { $0.anchor.sceneID == sceneID && [.unread, .read, .accepted].contains($0.status) }
    }
    var pendingClaims: [NarrativeClaim] {
        guard let sceneID, let manuscript else { return [] }
        return library.claims.filter { $0.sceneID == sceneID && [.pending, .conflict, .ambiguous].contains($0.status) && $0.anchor.revision == manuscript.revision }
    }

    init() {
        connectEditor()
        do {
            let args = CommandLine.arguments
            let mixedSmoke = args.contains("--mixed-chapter-smoke")
            quietTime = mixedSmoke
            let directory: URL
            if let index = args.firstIndex(of: "--library"), args.indices.contains(index + 1),
               !args[index + 1].hasPrefix("--") {
                directory = URL(fileURLWithPath: args[index + 1], isDirectory: true)
            } else {
                if mixedSmoke { throw NativeSmoke.Failure("Mixed chapter smoke requires an explicit disposable --library directory") }
                directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                    .appendingPathComponent("Writers Guild", isDirectory: true)
            }
            if mixedSmoke { try MixedChapterSmoke.checkLibraryDirectory(directory) }
            try open(directory)
        } catch { self.error = error.localizedDescription; status = "Library could not be opened; original files untouched." }
    }

    private func connectEditor() {
        editor.onChange = { [weak self] document in self?.documentChanged(document) }
        editor.onAnnotationClick = { [weak self] id in self?.selectObservation(id) }
        editor.onError = { [weak self] message in self?.error = message }
    }

    func open(_ directory: URL) throws {
        let nextStore = try LibraryStore(directory: directory)
        var next = try nextStore.load()
        if next.worlds.isEmpty {
            next = Greyhaven.make()
            try nextStore.save(next)
        }
        cancelReviews()
        if store != nil {
            // A different library can legitimately reuse scene IDs. Never let its
            // pending bridge callbacks overwrite this library's documents.
            editor.onChange = nil
            editor.onAnnotationClick = nil
            editor.onError = nil
            editor = EditorController()
            connectEditor()
        }
        store = nextStore
        library = next
        worldID = next.worlds.first?.id
        activate(initialBlock(in: worldID))
        status = "Saved locally · \(directory.lastPathComponent)"
    }

    func chooseLibrary() {
        Task {
            await transition {
                let panel = NSOpenPanel()
                panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
                panel.prompt = "Open Library"; panel.message = "Choose a Writers Guild library folder. An empty folder starts with Greyhaven."
                guard panel.runModal() == .OK, let url = panel.url else { return false }
                do { try open(url); return true }
                catch { self.error = error.localizedDescription; return false }
            }
        }
    }

    @discardableResult
    func switchBlock(_ id: ID) async -> Bool {
        await transition { activate(id) }
    }

    private func initialBlock(in worldID: ID?) -> ID? {
        for story in library.stories where story.worldID == worldID {
            for chapter in library.chapters where chapter.storyID == story.id {
                if let block = chapter.blocks.first { return block.id }
            }
        }
        return nil
    }

    @discardableResult
    private func activate(_ id: ID?) -> Bool {
        if let id {
            guard let chapter = library.chapter(containing: id),
                  let story = library.stories.first(where: { $0.id == chapter.storyID }) else { return false }
            worldID = story.worldID
        }
        cancelReviews()
        blockID = id
        selectedObservationID = nil
        route = "writing"
        if let document = manuscript {
            editor.load(document)
            refreshAnnotations()
        }
        return true
    }

    func selectWorld(_ id: ID) async {
        guard !switching else { return }
        guard id != worldID else { route = "writing"; return }
        await transition {
            guard library.worlds.contains(where: { $0.id == id }) else { return false }
            worldID = id
            return activate(initialBlock(in: id))
        }
    }

    @discardableResult
    private func transition(_ select: () -> Bool) async -> Bool {
        guard !switching else { return false }
        switching = true
        defer { switching = false }
        guard await flush(), select() else { return false }
        if route == "writing", let sceneID {
            do { try await waitForEditor(sceneID: sceneID) }
            catch { self.error = error.localizedDescription }
        }
        return true
    }

    func documentChanged(_ document: Manuscript) {
        guard let index = library.manuscripts.firstIndex(where: { $0.sceneID == document.sceneID }),
              document.revision >= library.manuscripts[index].revision else { return }
        guard document != library.manuscripts[index] else { return }
        library.manuscripts[index] = document
        let isSelectedScene = document.sceneID == blockID
        for index in library.observations.indices where library.observations[index].anchor.sceneID == document.sceneID {
            if [.unread, .read, .accepted].contains(library.observations[index].status) { library.observations[index].status = .obsolete }
        }
        if isSelectedScene {
            cancelReviews()
            refreshAnnotations()
        }
        status = "Saving…"
        saveTask?.cancel()
        saveTask = Task {
            do { try await Task.sleep(for: .milliseconds(250)); save() } catch { }
        }
        if isSelectedScene && !quietTime { review(deliberate: false) }
    }

    @discardableResult
    func flush() async -> Bool {
        saveTask?.cancel()
        if let sceneID {
            do {
                try await waitForEditor(sceneID: sceneID)
                documentChanged(try await editor.export())
            }
            catch { self.error = "Could not finish saving the editor: \(error.localizedDescription)"; return false }
        }
        saveTask?.cancel()
        return save()
    }

    private func waitForEditor(sceneID: ID) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !editor.isLoaded || editor.loadedSceneID != sceneID {
            if let message = editor.lastError { throw EditorBridgeError.unavailable(message) }
            guard ContinuousClock.now < deadline else { throw EditorBridgeError.unavailable("The selected manuscript did not finish loading.") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @discardableResult
    func save() -> Bool { save(library) }

    private func save(_ snapshot: Library) -> Bool {
        guard let store else { error = "No writable library is open."; return false }
        do { try store.save(snapshot); status = "Saved locally"; return true }
        catch { self.error = error.localizedDescription; status = "Save failed — keep this window open"; return false }
    }

    private func commitCreation(_ next: Library) -> Bool {
        guard save(next) else { return false }
        library = next
        return true
    }

    func createWorld(name: String) async -> Bool {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return false }
        return await transition {
            let newWorld = World(name: value)
            var next = library
            next.worlds.append(newWorld)
            if next.agents.isEmpty { next.agents = DeterministicAnalyzer.defaultAgents }
            guard commitCreation(next) else { return false }
            worldID = newWorld.id
            return activate(nil)
        }
    }

    func createStory(title: String) async -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let worldID, !title.isEmpty else { return false }
        return await transition {
            let story = Story(worldID: worldID, title: title)
            let opening = Scene(storyID: story.id, title: "Opening", time: 1)
            var next = library
            next.stories.append(story)
            next.chapters.append(Chapter(storyID: story.id, blocks: [.scene(opening.id)]))
            next.scenes.append(opening)
            next.manuscripts.append(Manuscript(sceneID: opening.id))
            guard commitCreation(next) else { return false }
            return activate(opening.id)
        }
    }

    func createScene(chapterID: ID, title: String, time: Int) async -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return false }
        return await transition {
            guard let index = library.chapters.firstIndex(where: { $0.id == chapterID }) else { return false }
            let scene = Scene(storyID: library.chapters[index].storyID, title: title, time: time)
            var next = library
            next.chapters[index].blocks.append(.scene(scene.id))
            next.scenes.append(scene)
            next.manuscripts.append(Manuscript(sceneID: scene.id))
            guard commitCreation(next) else { return false }
            return activate(scene.id)
        }
    }

    func addLore(title: String) async -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let worldID, !title.isEmpty else { return false }
        return await transition {
            let lore = Lore(worldID: worldID, title: title)
            var next = library
            next.lore.append(lore)
            guard commitCreation(next) else { return false }
            selectedLoreID = lore.id
            route = "lore"
            return true
        }
    }

    func review(deliberate: Bool) {
        guard let scene, let manuscript, let worldID, deliberate || !quietTime else { return }
        cancelReviews()
        if deliberate {
            for agent in library.agents where agent.enabled {
                for category in agent.categories {
                    _ = AgentMemoryEngine.recall(agentID: agent.id, worldID: worldID, category: category, in: &library)
                }
            }
        }
        var snapshot = library
        snapshot.agents = AgentMemoryEngine.adjustedAgents(in: library, worldID: worldID)
        let context = ReviewContext(library: snapshot, scene: scene, manuscript: manuscript)
        let run = ReviewRun(sceneID: scene.id, revision: manuscript.revision, status: "running")
        if deliberate { library.reviewRuns.append(run); reviewing = true; status = "The Guild is reading…" }
        coordinator.review(context, delay: deliberate ? .zero : .seconds(2), model: deliberate && provider.isAvailable ? provider : nil) { [weak self] result, message in
            guard let self, self.sceneID == scene.id, self.manuscript?.revision == manuscript.revision else { return }
            self.reviewing = false
            for index in self.library.observations.indices where self.library.observations[index].anchor.sceneID == scene.id && [.unread, .read].contains(self.library.observations[index].status) {
                self.library.observations[index].status = .obsolete
            }
            let prior = self.library.observations.filter { $0.anchor.sceneID == scene.id && [.dismissed, .markedIntentional, .accepted].contains($0.status) }
            let fresh = result.observations.filter { observation in
                !prior.contains { $0.agentID == observation.agentID && $0.category == observation.category && $0.anchor.quote == observation.anchor.quote && $0.anchor.prefix == observation.anchor.prefix && $0.anchor.suffix == observation.anchor.suffix }
            }
            let replacedIDs = Set(fresh.map(\.id))
            self.library.observations.removeAll { replacedIDs.contains($0.id) }
            self.library.observations.append(contentsOf: fresh)
            self.library.claims.removeAll { $0.sceneID == scene.id && $0.status != .accepted && $0.status != .rejected }
            let decidedIDs = Set(self.library.claims.map(\.id))
            self.library.claims.append(contentsOf: result.claims.filter { !decidedIDs.contains($0.id) })
            if let index = self.library.reviewRuns.firstIndex(where: { $0.id == run.id }) { self.library.reviewRuns[index].status = message == nil ? "completed" : "completedWithModelError" }
            else { self.library.reviewRuns.append(ReviewRun(sceneID: scene.id, revision: manuscript.revision, status: "completedLocal")) }
            self.save(); self.refreshAnnotations()
            self.status = message ?? "Guild review complete · \(fresh.count) observations"
        }
    }

    func refreshAnnotations() {
        guard sceneID != nil else { return }
        editor.annotate(quietTime ? [] : observations.filter { $0.status != .accepted })
    }

    func selectObservation(_ id: ID) {
        guard let sceneID,
              let index = library.observations.firstIndex(where: { $0.id == id && $0.anchor.sceneID == sceneID }) else { return }
        selectedObservationID = id
        if library.observations[index].status == .unread {
            library.observations[index].status = .read; save()
        }
        editor.scrollTo(id)
    }

    func feedback(_ observation: AgentObservation, action: ObservationStatus) {
        guard let worldID, let index = library.observations.firstIndex(where: { $0.id == observation.id }) else { return }
        guard library.observations[index].status != action else { return }
        library.observations[index].status = action
        let event = FeedbackEvent(observationID: observation.id, agentID: observation.agentID, worldID: worldID, category: observation.category, action: action)
        AgentMemoryEngine.record(feedback: event, observation: observation, in: &library)
        save(); refreshAnnotations()
    }

    func endSession() {
        Task {
            guard await flush(), let worldID else { return }
            let summary = AgentMemoryEngine.consolidate(worldID: worldID, in: &library)
            save(); status = summary; route = "guild"
        }
    }

    private func cancelReviews() {
        coordinator.cancel()
        reviewing = false
        for index in library.reviewRuns.indices where library.reviewRuns[index].status == "running" {
            library.reviewRuns[index].status = "cancelled"
        }
    }

    func showEvidence(_ reference: EvidenceReference) { evidence = reference }
    func navigateEvidence(_ reference: EvidenceReference) {
        let targetID = reference.anchor?.sceneID ?? reference.sourceID
        if library.scenes.contains(where: { $0.id == targetID }) {
            Task { await switchBlock(targetID) }
        } else if library.lore.contains(where: { $0.id == reference.sourceID }) {
            selectedLoreID = reference.sourceID
            route = "lore"
        } else if library.entities.contains(where: { $0.id == reference.sourceID }) {
            route = "state"
        }
    }
}
