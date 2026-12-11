import Foundation

/// How the app and the Roger That keyboard work together. iOS does not let keyboards use the microphone, so the app
/// records and transcribes, and the keyboard types the text. They share small JSON files in the app group container
/// and wake each other with Darwin notifications. Each file has one writer.
enum KeyboardLink {
    static let appGroup = "group.com.fluidminimal.rogerthat"
    /// Shared setting (app group defaults): the keyboard corrects misspelled words when a space is typed.
    static let autocorrectKey = "keyboardAutocorrect"
    static let urlScheme = "rogerthat"

    enum Signal: String {
        /// Keyboard to app: read `command.json`.
        case command = "com.fluidminimal.rogerthat.command"
        /// App to keyboard: read `host.json`.
        case hostChanged = "com.fluidminimal.rogerthat.host"
        /// Keyboard to app: read `keyboard.json`.
        case keyboardSeen = "com.fluidminimal.rogerthat.keyboard"
    }

    /// The app writes its heartbeat this often while it can start listening without being opened.
    static let heartbeatInterval: TimeInterval = 1
    /// A heartbeat older than this means the app is suspended or gone.
    static let answeringWindow: TimeInterval = 3
    /// A finished dictation is typed when the keyboard comes back within this time.
    static let resultLifetime: TimeInterval = 300

    /// Opens the app and starts recording a new note (widgets, the Lock Screen button, Siri).
    static let recordURL = URL(string: "\(urlScheme)://record")!

    static func dictateURL(requestID: String) -> URL {
        var components = URLComponents()
        components.scheme = self.urlScheme
        components.host = "dictate"
        components.queryItems = [URLQueryItem(name: "request", value: requestID)]
        return components.url!
    }
}

/// What the app tells the keyboard. Written only by the app.
struct HostState: Codable, Equatable {
    enum Phase: String, Codable {
        /// Not running, or running but unable to start the microphone from the background.
        case off
        /// Can start listening as soon as the keyboard asks.
        case ready
        case listening
        case transcribing
    }

    var phase: Phase = .off
    /// The keyboard dictation in progress; nil while the app records a note.
    var requestID: String?
    var liveText = ""
    var heartbeat = Date.distantPast
    var result: DictationResult?
    var problem: String?
    /// The keyboard dictation `problem` is about; nil when it is about a note.
    var problemRequestID: String?

    var isAnswering: Bool {
        self.phase != .off && Date().timeIntervalSince(self.heartbeat) < KeyboardLink.answeringWindow
    }
}

struct DictationResult: Codable, Equatable {
    var requestID: String
    var text: String
    var finishedAt: Date
}

/// What the keyboard asks the app to do. Written only by the keyboard.
struct KeyboardCommand: Codable, Equatable {
    enum Kind: String, Codable {
        case start, stop, cancel
    }

    var kind: Kind
    var requestID: String
    var sentAt: Date
}

/// What the keyboard last saw and asked for. Written only by the keyboard.
struct KeyboardStatus: Codable, Equatable {
    var lastSeen: Date
    var hasFullAccess: Bool
    /// The last dictation this keyboard asked for.
    var pendingRequestID: String?
    /// The last dictation whose text the keyboard typed.
    var insertedRequestID: String?
}

enum SharedFile: String {
    case host = "host.json"
    case command = "command.json"
    case keyboard = "keyboard.json"

    private var url: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: KeyboardLink.appGroup)?
            .appendingPathComponent(self.rawValue)
    }

    func read<Value: Decodable>(_ type: Value.Type) -> Value? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    @discardableResult
    func write<Value: Encodable>(_ value: Value) -> Bool {
        guard let url, let data = try? JSONEncoder().encode(value) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }
}
