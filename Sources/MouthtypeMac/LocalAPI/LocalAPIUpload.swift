import Darwin
import Foundation
import MouthtypeCore

/// The private folder one run writes its uploads to. Its name carries the process ID, so a later run can tell a crashed
/// run's leftovers from a running server's files.
struct LocalAPIFolder: Sendable {
    static let prefix = "mouthtype-api-"
    let url: URL

    init(in parent: URL = FileManager.default.temporaryDirectory) throws {
        Self.removeLeftovers(in: parent)
        // mkdtemp makes a new folder that only this user can open (0700).
        var template = Array(parent.appendingPathComponent("\(Self.prefix)\(getpid())-XXXXXX").path.utf8CString)
        let path = template.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress.flatMap { mkdtemp($0) }.map { String(cString: $0) }
        }
        guard let path else { throw CocoaError(.fileWriteUnknown) }
        url = URL(filePath: path, directoryHint: .isDirectory)
    }

    static func removeLeftovers(in parent: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        for name in names where name.hasPrefix(prefix) {
            guard let pid = Int32(name.dropFirst(prefix.count).prefix { $0 != "-" }), pid > 0, kill(pid, 0) != 0, errno == ESRCH else { continue }
            let folder = parent.appendingPathComponent(name)
            var info = stat()
            // Only a real folder of ours. A link or another user's folder with this name is left alone.
            guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

/// A finished form: the file on disk and the fields the server reads.
struct LocalAPIForm: Sendable {
    let file: URL
    let fields: [(name: String, value: String)]

    func values(_ name: String) -> [String] { fields.filter { $0.name == name }.map(\.value) }
}

/// Takes one request's parts as they arrive: the file goes to disk, the few fields that matter stay in memory and
/// everything else is dropped. Every refusal it throws is the response to send.
final class LocalAPIUpload {
    static let maximumFieldBytes = 1024
    private static let fieldNames: Set<String> = ["model", "language", "response_format", "stream", "timestamp_granularities[]"]
    private static let singleFields: Set<String> = ["model", "language", "response_format"]

    private enum Target {
        case file(FileHandle)
        case field(name: String, value: Data)
        case ignored
    }

    private let folder: URL
    private let maximumFileBytes: Int
    private var target = Target.ignored
    private var fields: [(name: String, value: String)] = []
    private var fileBytes = 0
    private(set) var file: URL?

    init(folder: URL, maximumFileBytes: Int) {
        self.folder = folder
        self.maximumFileBytes = maximumFileBytes
    }

    func receive(_ event: MultipartEvent) throws {
        switch event {
        case .begin(let part):
            if part.name == "file" {
                target = .file(try create(named: part.filename))
            } else if part.filename == nil, Self.fieldNames.contains(part.name) {
                guard !Self.singleFields.contains(part.name) || !fields.contains(where: { $0.name == part.name }) else {
                    throw LocalAPIResponse.error(400, "A form field was sent twice.", param: part.name)
                }
                target = .field(name: part.name, value: Data())
            } else {
                target = .ignored
            }
        case .data(let data):
            switch target {
            case .file(let handle):
                fileBytes += data.count
                guard fileBytes <= maximumFileBytes else { throw LocalAPIRouter.tooLarge }
                do { try handle.write(contentsOf: data) } catch { throw Self.unsaved }
            case .field(let name, var value):
                value.append(data)
                guard value.count <= Self.maximumFieldBytes else { throw LocalAPIResponse.error(400, "A form field is too long.", param: name) }
                target = .field(name: name, value: value)
            case .ignored:
                break
            }
        case .end:
            switch target {
            case .file(let handle):
                do { try handle.close() } catch { throw Self.unsaved }
            case .field(let name, let value):
                guard let text = String(data: value, encoding: .utf8) else { throw LocalAPIResponse.error(400, "A form field isn't text.", param: name) }
                fields.append((name, text))
            case .ignored:
                break
            }
            target = .ignored
        }
    }

    private static var unsaved: LocalAPIResponse { .error(500, "Could not save the upload.") }

    /// The file gets a name of our own. Only a known extension survives from the client's, which the decoder needs.
    private func create(named filename: String?) throws -> FileHandle {
        guard file == nil else { throw LocalAPIResponse.error(400, "Send one file.", param: "file") }
        guard let filename else { throw LocalAPIResponse.error(400, "Send file as a file, with a name.", param: "file") }
        guard let dot = filename.lastIndex(of: "."),
            let known = AudioFileTypes.extensions.first(where: { $0 == filename[filename.index(after: dot)...].lowercased() })
        else { throw LocalAPIResponse.error(400, AudioFileError.unsupportedFormat.localizedDescription, param: "file") }
        let url = folder.appendingPathComponent("\(UUID().uuidString).\(known)", isDirectory: false)
        // macOS clears old temporary folders, and a server can outlive one. This does nothing while it's there.
        mkdir(folder.path, 0o700)
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Self.unsaved }
        file = url
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    func form() throws -> LocalAPIForm {
        guard let file else { throw LocalAPIResponse.error(400, "Send a file.", param: "file") }
        return LocalAPIForm(file: file, fields: fields)
    }

    /// Removes the file. Safe to call more than once.
    func discard() {
        target = .ignored
        if let file { try? FileManager.default.removeItem(at: file) }
    }
}
