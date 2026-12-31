import CorvanibCore
import Foundation

/// Lifecycle of in-app live voice dictation inside a Quill note.
enum QuillDictationPhase: Equatable {
    case idle
    case recording
    case transcribing

    var isActive: Bool {
        self != .idle
    }
}

/// Host-side proxy for Quill inside `Corvanib.app`.
/// The real editor, `NSWindow`, and note CRUD live inside `Quill.app` (`Sources/QuillApp/`);
/// this proxy preserves the `AppController` / `MenuContent` / `GitSyncController` surface and
/// relays actions and state over `DockHelperManager`'s Unix domain socket IPC.
@MainActor
final class QuillController: ObservableObject {
    static let autoTidyVoiceDefaultsKey = "quillAutoTidyVoiceNotes"

    let store: NoteStore
    let dictionary: DictionaryStore
    private weak var appController: AppController?

    var onNotesChanged: (() -> Void)?
    var onActiveNoteChanged: ((ActiveQuillSnapshot?) -> Void)?

    @Published private(set) var dictationPhase: QuillDictationPhase = .idle
    @Published private(set) var isDictating: Bool = false
    @Published private(set) var isTidyingMarkdown: Bool = false
    @Published private(set) var currentActiveNoteSnapshot: ActiveQuillSnapshot?

    init(store: NoteStore = NoteStore(), dictionary: DictionaryStore) {
        self.store = store
        self.dictionary = dictionary
    }

    func attach(appController: AppController) {
        self.appController = appController
        appController.installQuillIPCIfNeeded()
    }

    func ensureLoaded() {
        appController?.installQuillIPCIfNeeded()
    }

    func flushPendingSave() {
        // Dirty note buffers live inside Quill.app, which flushes synchronously on switch/close/quit.
    }

    func reloadFromDisk() async {
        DockHelperManager.shared.send(.quillReloadFromDisk, to: .quill)
    }

    func setNotesDirectory(_ url: URL?, pushToHelper: Bool = true) {
        store.setDirectory(url)
        if pushToHelper {
            appController?.pushQuillPreferencesToHelper()
        }
    }

    func openNote(id: UUID, fallbackURL: URL? = nil) {
        appController?.installQuillIPCIfNeeded()
        DockHelperManager.shared.ensureLaunched(.quill, andSend: .quillOpenNote(id: id, filePath: fallbackURL?.path))
    }

    func openNote(at fileURL: URL) {
        appController?.installQuillIPCIfNeeded()
        DockHelperManager.shared.ensureLaunched(.quill, andSend: .quillOpenNote(id: nil, filePath: fileURL.path))
    }

    func createNewNote(startDictating: Bool = false, focusEditorAfterCreate: Bool = false) {
        appController?.installQuillIPCIfNeeded()
        DockHelperManager.shared.ensureLaunched(.quill, andSend: .quillNewNote(startDictating: startDictating))
    }

    func startDictation() {
        DockHelperManager.shared.send(.quillGlobalDictationHotkey(pressed: true), to: .quill)
    }

    func stopDictation() {
        DockHelperManager.shared.send(.quillGlobalDictationHotkey(pressed: false), to: .quill)
    }

    // MARK: - Host IPC State Updates

    func setDictationPhase(_ phase: QuillDictationPhase) {
        if dictationPhase != phase {
            dictationPhase = phase
        }
        let dictating = phase.isActive
        if isDictating != dictating {
            isDictating = dictating
        }
    }

    func setDictating(_ dictating: Bool) {
        setDictationPhase(dictating ? (dictationPhase.isActive ? dictationPhase : .recording) : .idle)
    }

    func setTidyingMarkdown(_ tidying: Bool) {
        if isTidyingMarkdown != tidying {
            isTidyingMarkdown = tidying
        }
    }

    func applyRemoteActiveNote(_ dto: QuillActiveNoteDTO) {
        let snapshot: ActiveQuillSnapshot?
        if let id = dto.id, !id.isEmpty, let title = dto.title {
            snapshot = ActiveQuillSnapshot(
                id: id,
                title: title,
                filePath: dto.filePath,
                tags: dto.tags,
                isPinned: dto.isPinned,
                wordCount: dto.wordCount,
                bodyPreview: dto.bodyPreview,
                updatedAt: dto.updatedAt ?? Date()
            )
        } else {
            snapshot = nil
        }
        currentActiveNoteSnapshot = snapshot
        onActiveNoteChanged?(snapshot)
    }

    func clearRemoteActiveNote() {
        guard currentActiveNoteSnapshot != nil else { return }
        currentActiveNoteSnapshot = nil
        onActiveNoteChanged?(nil)
    }

    func handleRemoteNoteChanged() {
        onNotesChanged?()
    }
}
