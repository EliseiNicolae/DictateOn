import Darwin
import Foundation

/// Installs a helper model from its hash-pinned archive into the folder FluidAudio loads it from.
nonisolated enum HelperModelArchiveDownloader {
    typealias Transport = @Sendable (URL, @escaping @Sendable (Int64, Int64) -> Void) async throws -> (URL, URLResponse)

    enum DownloadError: LocalizedError {
        case invalidDescriptor
        case invalidResponse
        case checksumMismatch
        case incompleteModel
        case insufficientSpace(required: Int64, available: Int64)
        case capacityUnavailable

        var errorDescription: String? {
            switch self {
            case .invalidDescriptor:
                return "This helper model has no valid pinned download."
            case .invalidResponse:
                return "The model server did not return the expected archive. Please try again."
            case .checksumMismatch:
                return "The downloaded helper model failed verification. Please try again."
            case .incompleteModel:
                return "The helper model archive is incomplete."
            case .insufficientSpace:
                return "There is not enough free disk space to install this helper model. Free some space and try again."
            case .capacityUnavailable:
                return "Available disk space could not be checked. Please try again."
            }
        }
    }

    /// A complete copy already in place is used as is, unless `replacingInstalled` asks for a fresh one.
    /// An incomplete folder (an interrupted older download) is replaced.
    static func ensurePresent(
        _ descriptor: HelperModelCatalog.Descriptor,
        in modelsDirectory: URL,
        replacingInstalled: Bool = false,
        transport: Transport? = nil
    ) async throws -> URL {
        let task = Task.detached(priority: .utility) {
            try await self.install(
                descriptor: descriptor,
                modelsDirectory: modelsDirectory,
                replacingInstalled: replacingInstalled,
                transport: transport
            )
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func install(
        descriptor: HelperModelCatalog.Descriptor,
        modelsDirectory: URL,
        replacingInstalled: Bool,
        transport: Transport?
    ) async throws -> URL {
        try Task.checkCancellation()
        guard self.isComponent(descriptor.folderName), modelsDirectory.isFileURL else {
            throw DownloadError.invalidDescriptor
        }
        let target = descriptor.cacheDirectory(in: modelsDirectory)
        if !replacingInstalled, descriptor.artifactsAreComplete(at: target) {
            return target
        }
        let checksum = descriptor.archiveSHA256
        guard let archiveURL = descriptor.archiveURL,
              SpeechModelDownloadSource.isArchiveURL(archiveURL),
              checksum.count == 64,
              checksum.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              descriptor.expectedDownloadBytes > 0,
              descriptor.expectedDownloadBytes <= HelperModelCatalog.maximumArchiveBytes
        else {
            throw DownloadError.invalidDescriptor
        }

        let manager = FileManager.default
        try manager.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)

        let required = descriptor.expectedDownloadBytes * 2 + (32 * 1024 * 1024)
        let available = try self.availableCapacity(at: modelsDirectory)
        guard available >= required else {
            throw DownloadError.insufficientSpace(required: required, available: available)
        }

        let stage = modelsDirectory.appendingPathComponent(".\(descriptor.folderName)-\(UUID().uuidString).staging", isDirectory: true)
        try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: stage) }

        let (downloaded, response): (URL, URLResponse)
        if let transport {
            (downloaded, response) = try await transport(archiveURL) { _, _ in }
        } else {
            let archiveSpec = CompactSpeechModelArchiveTransport.ArchiveSpec(
                url: archiveURL,
                folderName: descriptor.folderName,
                sha256: checksum,
                expectedBytes: descriptor.expectedDownloadBytes,
                maximumBytes: HelperModelCatalog.maximumArchiveBytes
            )
            (downloaded, response) = try await CompactSpeechModelArchiveTransport.downloadArchive(
                archiveSpec,
                in: modelsDirectory,
                progress: { _, _ in }
            )
        }
        let archive = stage.appendingPathComponent("archive.tar")
        do {
            try manager.moveItem(at: downloaded, to: archive)
        } catch {
            try? manager.removeItem(at: downloaded)
            throw error
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              http.url?.scheme == "https",
              let attrs = try? manager.attributesOfItem(atPath: archive.path),
              (attrs[.size] as? NSNumber)?.int64Value == descriptor.expectedDownloadBytes
        else {
            throw DownloadError.invalidResponse
        }
        guard try ParakeetArchiveInstaller.sha256(of: archive) == checksum else {
            throw DownloadError.checksumMismatch
        }

        let extraction = stage.appendingPathComponent("extracted", isDirectory: true)
        let extracted = try ParakeetArchiveInstaller.unpack(
            archive: archive,
            folderName: descriptor.folderName,
            staging: extraction,
            manifestSHA256: nil,
            maximumBytes: HelperModelCatalog.maximumArchiveBytes
        )
        guard descriptor.artifactsAreComplete(at: extracted) else {
            throw DownloadError.incompleteModel
        }
        try Task.checkCancellation()

        // Swap with what is there, so the old folder leaves with the stage; otherwise publish only if still absent.
        let replacing = (try? manager.attributesOfItem(atPath: target.path)) != nil
        let result = extracted.withUnsafeFileSystemRepresentation { source in
            target.withUnsafeFileSystemRepresentation { destination in
                renameatx_np(AT_FDCWD, source, AT_FDCWD, destination, UInt32(replacing ? RENAME_SWAP : RENAME_EXCL))
            }
        }
        guard result == 0 else {
            let code = errno
            // Another process published a complete copy first.
            if code == EEXIST, descriptor.artifactsAreComplete(at: target) { return target }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        return target
    }

    private static func availableCapacity(at directory: URL) throws -> Int64 {
        if let capacity = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           capacity >= 0
        {
            return capacity
        }
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        guard let bytes = attributes[.systemFreeSize] as? NSNumber, bytes.int64Value >= 0 else {
            throw DownloadError.capacityUnavailable
        }
        return bytes.int64Value
    }

    private static func isComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }
}
