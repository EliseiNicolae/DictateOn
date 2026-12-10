import Foundation

/// Removes what the usage analytics of earlier versions left on this Mac:
/// the install ID and the events still waiting to be sent.
enum RetiredAnalyticsCleanup {
    nonisolated static func run(
        defaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) {
        defaults.removeObject(forKey: "AnalyticsAnonymousInstallID")
        // Earlier versions read a missing preference as "share", so it stays, switched off,
        // for anyone who rolls back to one of them.
        defaults.set(false, forKey: "ShareAnonymousAnalytics")

        guard let applicationSupport = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else { return }
        let directoryName = Bundle.main.bundleIdentifier ?? "FluidVoice"
        let analyticsDirectory = applicationSupport
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent("Analytics", isDirectory: true)
        try? fileManager.removeItem(at: analyticsDirectory)
    }
}
