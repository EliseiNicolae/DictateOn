import Foundation

/// Where the speech model archives come from: the "Speech models" release of the Roger That repository.
/// GitHub answers every release download with a redirect to its own file storage, which then serves the bytes.
nonisolated enum SpeechModelDownloadSource {
    static let releaseURL = "https://github.com/EliseiNicolae/RogerThat/releases/download/models-v1/"
    private static let releasePathPrefix = "/EliseiNicolae/RogerThat/releases/download/"
    private static let storageHosts: Set<String> = ["release-assets.githubusercontent.com", "objects.githubusercontent.com"]

    static func archiveURL(_ fileName: String) -> URL? {
        URL(string: self.releaseURL + fileName)
    }

    /// A tar in one of this repository's releases.
    static func isArchiveURL(_ url: URL) -> Bool {
        let pathComponents = url.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        return url.scheme == "https" && url.host == "github.com" && url.port == nil
            && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
            && url.path.hasPrefix(self.releasePathPrefix) && url.path.hasSuffix(".tar")
            && pathComponents.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// GitHub's file storage, the only place a release download may redirect to.
    static func isStorageURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host.map(self.storageHosts.contains) == true
            && url.port == nil && url.user == nil && url.password == nil
    }
}
