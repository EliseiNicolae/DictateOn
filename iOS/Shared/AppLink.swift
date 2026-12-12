import Foundation

/// The app's `rogerthat://` link, shared with the widgets, and its app group.
enum AppLink {
    /// The app group container, where the diagnostics log is kept.
    static let appGroup = "group.com.fluidminimal.rogerthat"
    static let urlScheme = "rogerthat"

    /// Opens the app and starts recording a new note (widgets, the Lock Screen button, Siri).
    static let recordURL = URL(string: "\(urlScheme)://record")!
}
