import MouthtypeCore

/// Whether the model that makes a meeting's notes is on disk.
enum NotesModelStatus: Equatable {
    /// Not on disk. `failure` says why the last download stopped.
    case missing(failure: String?)
    case downloading(fraction: Double)
    case downloaded
}

/// What Transcribe File asks of the Thorough model to make a meeting's notes. `CleanupSelection` is the real one.
@MainActor protocol MeetingNotesModel: AnyObject {
    var notesModelName: String { get }
    var notesModelSizeMB: Int { get }
    var notesModelStatus: NotesModelStatus { get }
    /// Runs only when the user asks.
    func downloadNotesModel()
    func cancelNotesModelDownload()
    /// Keeps the model wanted from the first call for some notes to the last.
    func holdNotesModel()
    func releaseNotesModel()
    /// One call. It waits its turn and gives way to a dictation or an edit.
    func generate(_ prompt: MeetingNotesPrompt) async throws -> String
}
