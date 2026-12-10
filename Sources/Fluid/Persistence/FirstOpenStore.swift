import Foundation

/// Remembers when the app was first opened, which tells a new install from an earlier one.
nonisolated enum FirstOpenStore {
    /// Existing installs already store their date under this name, so it stays.
    private static let firstOpenAtKey = "AnalyticsFirstOpenAt"

    /// Returns whether this is the first recorded launch.
    @discardableResult
    static func ensureFirstOpenRecorded() -> Bool {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: self.firstOpenAtKey) == nil {
            defaults.set(Date().timeIntervalSince1970, forKey: self.firstOpenAtKey)
            return true
        }
        return false
    }

    static var firstOpenAt: Date? {
        let timestamp = UserDefaults.standard.double(forKey: self.firstOpenAtKey)
        return timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil
    }
}
