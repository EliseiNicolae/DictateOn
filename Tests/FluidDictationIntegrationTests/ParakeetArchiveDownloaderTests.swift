import CryptoKit
import Darwin
@testable import Roger_That_Debug
import FluidAudio
import Foundation
import XCTest

final nonisolated class ParakeetArchiveDownloaderTests: XCTestCase {
    func testValidTarPublishesCompleteModelWithRealByteProgressAndPreservesSiblings() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let recorder = ProgressRecorder()
        let result = try await fixture.install(progress: recorder.record)
        XCTAssertEqual(result, fixture.target)
        XCTAssertTrue(ParakeetArchiveDownloader.artifactsAreComplete(at: result, descriptor: fixture.descriptor))
        XCTAssertTrue(fixture.descriptor.artifactsAreComplete(at: result))
        XCTAssertEqual(recorder.values.filter { $0.phase == .downloading }.compactMap(\.fractionCompleted), [0.5, 1])
        XCTAssertEqual(recorder.values.last?.phase, .loading)
        try fixture.assertPreservedSiblingsAndNoStage()
    }

    func testInstalledCompleteCacheSkipsNetwork() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.install()
        let result = try await ParakeetArchiveDownloader.ensurePresent(descriptor: fixture.descriptor, in: fixture.models, transport: { _, _ in
            XCTFail("An installed model must not use the network")
            throw ProbeFailure.injected
        })
        XCTAssertEqual(result, fixture.target)
        try fixture.assertPreservedSiblingsAndNoStage()
    }

    func testCancellationAtCompletedArchiveHandoffCleansReadyFileWithoutPublishing() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let directory = fixture.models.appendingPathComponent(".compact-downloads/\(fixture.descriptor.folderName)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ready = directory.appendingPathComponent("ready-\(getpid())-\(UUID().uuidString).tar")
        do {
            _ = try await ParakeetArchiveDownloader.ensurePresent(
                descriptor: fixture.descriptor,
                in: fixture.models,
                transport: { url, _ in
                    try fixture.archive.write(to: ready)
                    let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                    // Cancel after a completed handoff exists, before its URL reaches
                    // the installer's first cancellation check.
                    withUnsafeCurrentTask { $0?.cancel() }
                    return (ready, response)
                }
            )
            XCTFail("Expected cancellation at the completed archive handoff")
        } catch is CancellationError {} catch { XCTFail("Expected CancellationError, got \(error)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: ready.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.target.path))
        try fixture.assertPreservedSiblingsAndNoStage()
    }

    func testWrongHashDoesNotExtractOrPublish() async throws {
        let fixture = try Fixture(checksum: String(repeating: "0", count: 64))
        defer { fixture.cleanup() }
        await self.expectFailure { _ = try await fixture.install() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.target.path))
        try fixture.assertPreservedSiblingsAndNoStage()
    }

    func testMissingCompiledArtifactDoesNotPublish() async throws {
        let fixture = try Fixture(omitLastArtifact: true)
        defer { fixture.cleanup() }
        await self.expectFailure { _ = try await fixture.install() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.target.path))
        try fixture.assertPreservedSiblingsAndNoStage()
    }

    func testWrongArchiveRootCannotWriteASibling() async throws {
        let fixture = try Fixture(rootName: "parakeet-tdt-0.6b-v2-coreml")
        defer { fixture.cleanup() }
        await self.expectFailure { _ = try await fixture.install() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.target.path))
        try fixture.assertPreservedSiblingsAndNoStage()
    }

    func testTraversalAndSymlinkEntriesAreRejected() async throws {
        for entry in [Entry(path: "../escape", data: Data("bad".utf8)), Entry(path: "parakeet-tdt-0.6b-v3-coreml/link", type: 50)] {
            let fixture = try Fixture(extraEntry: entry)
            defer { fixture.cleanup() }
            await self.expectFailure { _ = try await fixture.install() }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.target.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.base.appendingPathComponent("escape").path))
            try fixture.assertPreservedSiblingsAndNoStage()
        }
    }

    func testCancellationDuringTransferCleansOwnedStageAndPreservesSiblings() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let started = Started()
        let task = Task {
            try await ParakeetArchiveDownloader.ensurePresent(descriptor: fixture.descriptor, in: fixture.models, transport: { _, _ in
                await started.signal()
                try await Task.sleep(for: .seconds(30))
                throw ProbeFailure.injected
            })
        }
        await started.wait()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected transfer cancellation")
        } catch is CancellationError {} catch { XCTFail("Expected CancellationError, got \(error)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.target.path))
        try fixture.assertPreservedSiblingsAndNoStage()
    }

    func testCancellationAfterHashBeforeExtractionNeverExposesPartialTarget() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        do {
            _ = try await fixture.install(progress: { progress in
                if progress.phase == .optimizing { withUnsafeCurrentTask { $0?.cancel() } }
            })
            XCTFail("Expected install cancellation")
        } catch is CancellationError {} catch { XCTFail("Expected CancellationError, got \(error)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.target.path))
        try fixture.assertPreservedSiblingsAndNoStage()
    }

    func testExistingIncompleteTargetAndCompetingPublishedTargetAreNeverOverwritten() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try FileManager.default.createDirectory(at: fixture.target, withIntermediateDirectories: false)
        let marker = fixture.target.appendingPathComponent("keep")
        try Data("keep".utf8).write(to: marker)
        await self.expectFailure { _ = try await fixture.install() }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "keep")
        try FileManager.default.removeItem(at: fixture.target)
        await self.expectFailure {
            _ = try await ParakeetArchiveDownloader.ensurePresent(descriptor: fixture.descriptor, in: fixture.models, transport: { _, progress in
                try FileManager.default.createDirectory(at: fixture.target, withIntermediateDirectories: false)
                try Data("keep".utf8).write(to: marker)
                return try fixture.transport(progress)
            })
        }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "keep")
        try fixture.assertPreservedSiblingsAndNoStage()
    }

    func testBadHTTPResponseAndWrongLengthCleanDownloadedFile() async throws {
        for status in [404, 200] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            await self.expectFailure {
                _ = try await ParakeetArchiveDownloader.ensurePresent(descriptor: fixture.descriptor, in: fixture.models, transport: { url, _ in
                    let file = fixture.base.appendingPathComponent("returned-download")
                    try Data("short response".utf8).write(to: file)
                    let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
                    return (file, response)
                })
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.base.appendingPathComponent("returned-download").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.target.path))
            try fixture.assertPreservedSiblingsAndNoStage()
        }
    }

    func testSymlinkCacheRootAndNestedInstalledLinksAreRejected() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let alias = fixture.base.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.models)
        await self.expectFailure { _ = try await ParakeetArchiveDownloader.ensurePresent(descriptor: fixture.descriptor, in: alias, transport: { _, _ in
            XCTFail("A symlink cache root must not download")
            throw ProbeFailure.injected
        }) }
        _ = try await fixture.install()
        let link = fixture.target.appendingPathComponent("unexpected-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.models.appendingPathComponent("parakeet-tdt-0.6b-v2-coreml"))
        XCTAssertFalse(ParakeetArchiveDownloader.artifactsAreComplete(at: fixture.target, descriptor: fixture.descriptor))
        await self.expectFailure { _ = try await fixture.install() }
        try fixture.assertPreservedSiblingsAndNoStage()
    }

    func testLowOrUnknownCapacityRefusesBeforeTransfer() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let required = fixture.descriptor.expectedDownloadBytes * 2 + 32 * 1024 * 1024
        for available in [Int64(0), required - 1, -1] {
            let calls = ProgressRecorder()
            do {
                _ = try await ParakeetArchiveDownloader.ensurePresent(
                    descriptor: fixture.descriptor,
                    in: fixture.models,
                    transport: { _, progress in calls.record(.preparingDownload); return try fixture.transport(progress) },
                    capacityReader: { directory in
                        XCTAssertEqual(directory, fixture.models)
                        XCTAssertFalse(Thread.isMainThread)
                        return available
                    }
                )
                XCTFail("Expected capacity refusal")
            } catch let error as ParakeetArchiveDownloader.DownloadError {
                if available < 0 {
                    guard case .capacityUnavailable = error else { return XCTFail("Expected unknown-capacity error, got \(error)") }
                } else {
                    guard case let .insufficientSpace(needed, free) = error else { return XCTFail("Expected low-space error, got \(error)") }
                    XCTAssertEqual(needed, required)
                    XCTAssertEqual(free, available)
                }
            }
            XCTAssertTrue(calls.values.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.target.path))
            try fixture.assertPreservedSiblingsAndNoStage()
        }
    }

    func testCapacityReaderFailureHasDefinedErrorAndNeverStartsTransfer() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        do {
            _ = try await ParakeetArchiveDownloader.ensurePresent(
                descriptor: fixture.descriptor,
                in: fixture.models,
                transport: { _, _ in XCTFail("Capacity must be checked before network"); throw ProbeFailure.injected },
                capacityReader: { _ in throw ProbeFailure.injected }
            )
            XCTFail("Expected unknown-capacity refusal")
        } catch let error as ParakeetArchiveDownloader.DownloadError {
            guard case .capacityUnavailable = error else { return XCTFail("Expected capacity error, got \(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.target.path))
        try fixture.assertPreservedSiblingsAndNoStage()
    }

    func testExactReservedCapacityAllowsFirstInstallOffMain() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let result = try await ParakeetArchiveDownloader.ensurePresent(
            descriptor: fixture.descriptor,
            in: fixture.models,
            transport: { _, progress in try fixture.transport(progress) },
            capacityReader: { _ in
                XCTAssertFalse(Thread.isMainThread)
                return fixture.descriptor.expectedDownloadBytes * 2 + 32 * 1024 * 1024
            }
        )
        XCTAssertTrue(ParakeetArchiveDownloader.artifactsAreComplete(at: result, descriptor: fixture.descriptor))
        try fixture.assertPreservedSiblingsAndNoStage()
    }

    // MARK: Helper models

    func testHelperModelsArePinnedToTheSpeechModelsRelease() throws {
        let expected: [(HelperModelCatalog.Descriptor, String, Int64, String)] = [
            (HelperModelCatalog.sileroVAD, "silero-vad-coreml", 1_073_664, "d27a0e11773c2efe534d35c1c310b005e674026ecfeef55e801d2e2923d11859"),
            (HelperModelCatalog.parakeetCTC110M, "parakeet-ctc-110m-coreml", 102_821_888, "9870d4c5a7ac94f8111fee7285bb74513595a590a002dd7b07c1dec71d0ba9b8"),
        ]
        XCTAssertEqual(HelperModelCatalog.descriptors, expected.map(\.0))
        for (descriptor, folder, bytes, sha256) in expected {
            let url = try XCTUnwrap(descriptor.archiveURL)
            XCTAssertEqual(url.absoluteString, "https://github.com/EliseiNicolae/RogerThat/releases/download/models-v1/\(folder).tar")
            XCTAssertTrue(SpeechModelDownloadSource.isArchiveURL(url))
            XCTAssertEqual(descriptor.folderName, folder)
            XCTAssertEqual(descriptor.expectedDownloadBytes, bytes)
            XCTAssertLessThanOrEqual(bytes, HelperModelCatalog.maximumArchiveBytes)
            XCTAssertEqual(descriptor.archiveSHA256, sha256)
        }
        XCTAssertEqual(HelperModelCatalog.defaultModelsDirectory(), CohereV2SpeechModelCatalog.defaultModelsDirectory())
    }

    #if arch(arm64)
    func testHelperModelsKeepFluidAudiosCacheFoldersAndFiles() throws {
        let vad = HelperModelCatalog.sileroVAD
        XCTAssertEqual(vad.folderName, Repo.vad.folderName)
        XCTAssertEqual(vad.requiredModelNames, [ModelNames.VAD.sileroVadFile])
        let ctc = HelperModelCatalog.parakeetCTC110M
        XCTAssertEqual(ctc.folderName, CtcModelVariant.ctc110m.repo.folderName)
        XCTAssertEqual(Set(ctc.requiredModelNames), ModelNames.CTC.requiredModels)
        XCTAssertTrue(ctc.requiredFiles.contains(ModelNames.CTC.vocabularyPath))
        // Vocabulary boosting reads the tokenizer from FluidAudio's own folder.
        let models = try XCTUnwrap(HelperModelCatalog.defaultModelsDirectory())
        XCTAssertEqual(ctc.cacheDirectory(in: models).standardizedFileURL, CtcModels.defaultCacheDirectory(for: .ctc110m).standardizedFileURL)
    }
    #endif

    func testHelperModelInstallsFromItsPinnedArchive() async throws {
        let fixture = try HelperFixture()
        defer { fixture.cleanup() }
        let calls = ProgressRecorder()
        let result = try await HelperModelArchiveDownloader.ensurePresent(fixture.descriptor, in: fixture.models, transport: fixture.transport(calls))
        XCTAssertEqual(result, fixture.target)
        XCTAssertEqual(calls.values.count, 1)
        XCTAssertTrue(fixture.descriptor.artifactsAreComplete(at: result))
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.appendingPathComponent("NOTICE.txt").path))
        try fixture.assertSiblingKeptAndNoStage()
    }

    func testHelperModelAnOlderBuildDownloadedIsUsedWithoutNetwork() async throws {
        let fixture = try HelperFixture()
        defer { fixture.cleanup() }
        try fixture.writeOlderBuildCopy(complete: true)
        let result = try await HelperModelArchiveDownloader.ensurePresent(fixture.descriptor, in: fixture.models, transport: { _, _ in
            XCTFail("An installed helper model must not use the network")
            throw ProbeFailure.injected
        })
        XCTAssertEqual(result, fixture.target)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.appendingPathComponent("older-build").path))
        try fixture.assertSiblingKeptAndNoStage()
    }

    func testIncompleteHelperModelIsReplacedAndAFreshCopyOnlyWhenAsked() async throws {
        let fixture = try HelperFixture()
        defer { fixture.cleanup() }
        try fixture.writeOlderBuildCopy(complete: false)
        let marker = fixture.target.appendingPathComponent("older-build")
        let calls = ProgressRecorder()
        let result = try await HelperModelArchiveDownloader.ensurePresent(fixture.descriptor, in: fixture.models, transport: fixture.transport(calls))
        XCTAssertEqual(calls.values.count, 1)
        XCTAssertTrue(fixture.descriptor.artifactsAreComplete(at: result))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        try Data("older".utf8).write(to: marker)
        _ = try await HelperModelArchiveDownloader.ensurePresent(fixture.descriptor, in: fixture.models, transport: fixture.transport(calls))
        XCTAssertEqual(calls.values.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        _ = try await HelperModelArchiveDownloader.ensurePresent(
            fixture.descriptor,
            in: fixture.models,
            replacingInstalled: true,
            transport: fixture.transport(calls)
        )
        XCTAssertEqual(calls.values.count, 2)
        XCTAssertTrue(fixture.descriptor.artifactsAreComplete(at: result))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        try fixture.assertSiblingKeptAndNoStage()
    }

    func testHelperModelWithWrongHashOrSizeIsNotPublished() async throws {
        for fixture in try [HelperFixture(checksum: String(repeating: "0", count: 64)), HelperFixture(extraBytes: 512)] {
            defer { fixture.cleanup() }
            do {
                _ = try await HelperModelArchiveDownloader.ensurePresent(fixture.descriptor, in: fixture.models, transport: fixture.transport(ProgressRecorder()))
                XCTFail("Expected verification failure")
            } catch let error as HelperModelArchiveDownloader.DownloadError {
                switch error {
                case .checksumMismatch, .invalidResponse: break
                default: XCTFail("Unexpected error \(error)")
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.target.path))
            try fixture.assertSiblingKeptAndNoStage()
        }
    }

    func testHelperModelThatFailsToLoadIsInstalledOnceMore() async throws {
        let fixture = try HelperFixture()
        defer { fixture.cleanup() }
        let calls = ProgressRecorder()
        let loads = ProgressRecorder()
        // Fails both times: the second error is the caller's.
        do {
            _ = try await HelperModelCatalog.load(fixture.descriptor, in: fixture.models, transport: fixture.transport(calls)) { _ in
                loads.record(.loading)
                throw ProbeFailure.injected
            }
            XCTFail("Expected the load error")
        } catch { XCTAssertTrue(error is ProbeFailure) }
        XCTAssertEqual(calls.values.count, 2)
        XCTAssertEqual(loads.values.count, 2)

        // Fails once, then loads from the fresh copy.
        let loaded = try await HelperModelCatalog.load(fixture.descriptor, in: fixture.models, transport: fixture.transport(calls)) { directory in
            loads.record(.loading)
            if loads.values.count == 3 { throw ProbeFailure.injected }
            return directory
        }
        XCTAssertEqual(loaded, fixture.target)
        XCTAssertEqual(calls.values.count, 3)

        // Cancellation is not a broken copy.
        do {
            _ = try await HelperModelCatalog.load(fixture.descriptor, in: fixture.models, transport: fixture.transport(calls)) { _ -> URL in
                throw CancellationError()
            }
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(calls.values.count, 3)
        try fixture.assertSiblingKeptAndNoStage()
    }

    /// Downloads both helper models from the release (about 100 MB), so it only runs when asked:
    /// `TEST_RUNNER_ROGERTHAT_HELPER_MODELS_DIR=<folder> xcodebuild test ...`. The folder is reused between runs.
    func testHelperModelsEndToEnd_downloadFromTheReleaseAndLoadWithoutHuggingFace() async throws {
        #if arch(arm64)
        guard let path = ProcessInfo.processInfo.environment["ROGERTHAT_HELPER_MODELS_DIR"], !path.isEmpty else {
            throw XCTSkip("Set ROGERTHAT_HELPER_MODELS_DIR to a folder for the helper model downloads")
        }
        let models = URL(fileURLWithPath: path, isDirectory: true)
        // Any Hugging Face request FluidAudio made would fail.
        let registry = ModelRegistry.baseURL
        ModelRegistry.baseURL = "https://huggingface.invalid"
        defer { ModelRegistry.baseURL = registry }
        let samples = try AudioFixtureLoader.load16kMonoFloatSamples(named: "dictation_fixture", ext: "wav")

        let vad = try await HelperModelCatalog.loadVadManager(in: models)
        let speech = try await vad.process(samples)
        print("Helper models E2E VAD: \(speech.map { String(format: "%.2f", $0.probability) }.joined(separator: " "))")
        XCTAssertTrue(speech.contains { $0.isVoiceActive })

        let ctc = try await HelperModelCatalog.loadCtcModels(in: models)
        let tokenizer = try await CtcTokenizer.load(from: HelperModelCatalog.parakeetCTC110M.cacheDirectory(in: models))
        XCTAssertEqual(ctc.vocabulary.count, 1024)
        let terms = ["fluid", "voice"].map { CustomVocabularyTerm(text: $0, ctcTokenIds: tokenizer.encode($0)) }
        XCTAssertTrue(terms.allSatisfy { $0.ctcTokenIds?.isEmpty == false })
        let spotted = try await CtcKeywordSpotter(models: ctc, blankId: ctc.vocabulary.count)
            .spotKeywordsWithLogProbs(audioSamples: samples, customVocabulary: CustomVocabularyContext(terms: terms))
        print("Helper models E2E CTC: \(spotted.detections.map { "\($0.term.text) \($0.score)" })")
        XCTAssertGreaterThan(spotted.totalFrames, 0)
        XCTAssertEqual(spotted.logProbs.first?.count, ctc.vocabulary.count + 1)
        XCTAssertTrue(spotted.detections.contains { $0.term.text == "voice" })

        // Installed now: loading again needs no download.
        let noNetwork: HelperModelArchiveDownloader.Transport = { _, _ in
            XCTFail("Installed helper models must not download")
            throw ProbeFailure.injected
        }
        _ = try await HelperModelCatalog.loadVadManager(in: models, transport: noNetwork)
        _ = try await HelperModelCatalog.loadCtcModels(in: models, transport: noNetwork)
        #else
        throw XCTSkip("The helper models need Apple Silicon")
        #endif
    }

    private func expectFailure(_ body: () async throws -> Void) async {
        do { try await body(); XCTFail("Expected archive installation to fail") } catch {}
    }

    private enum ProbeFailure: Error { case injected }

    private actor Started {
        private var started = false
        private var continuation: CheckedContinuation<Void, Never>?
        func signal() { self.started = true; self.continuation?.resume(); self.continuation = nil }
        func wait() async {
            if self.started { return }
            await withCheckedContinuation { self.continuation = $0 }
        }
    }

    private final class ProgressRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var progress: [ModelPreparationProgress] = []
        var values: [ModelPreparationProgress] { self.lock.withLock { self.progress } }
        func record(_ value: ModelPreparationProgress) { self.lock.withLock { self.progress.append(value) } }
    }

    private struct Entry {
        let path: String
        var data = Data()
        var type: UInt8 = 48
    }

    private struct Fixture: Sendable {
        let base: URL
        let models: URL
        let descriptor: ParakeetSpeechModelCatalog.Descriptor
        let archive: Data
        var target: URL { self.descriptor.cacheDirectory(in: self.models) }

        init(
            checksum: String? = nil,
            omitLastArtifact: Bool = false,
            rootName: String = "parakeet-tdt-0.6b-v3-coreml",
            extraEntry: Entry? = nil,
            artifactContents: String = "fixture"
        ) throws {
            self.base = FileManager.default.temporaryDirectory.appendingPathComponent("ParakeetArchiveDownloaderTests-" + UUID().uuidString, isDirectory: true)
            self.models = self.base.appendingPathComponent("Models", isDirectory: true)
            try FileManager.default.createDirectory(at: self.models, withIntermediateDirectories: true)
            for name in Self.siblingNames {
                let sibling = self.models.appendingPathComponent(name, isDirectory: true)
                try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
                try Data(name.utf8).write(to: sibling.appendingPathComponent("keep"))
            }
            let source = ParakeetSpeechModelCatalog.v3
            var entries = source.requiredModelNames.flatMap { name in
                ["coremldata.bin", "metadata.json", "weights/weight.bin"].map {
                    Entry(path: "\(rootName)/\(name)/\($0)", data: Data(artifactContents.utf8))
                }
            }
            if omitLastArtifact { entries.removeLast() }
            entries.append(Entry(path: "\(rootName)/\(source.vocabularyFile)", data: Data("{}".utf8)))
            if let extraEntry { entries.append(extraEntry) }
            self.archive = Self.tar(entries)
            self.descriptor = .init(
                modelID: source.modelID,
                variant: source.variant,
                folderName: source.folderName,
                expectedDownloadBytes: Int64(self.archive.count),
                archiveURL: source.archiveURL,
                archiveSHA256: checksum ?? SHA256.hash(data: self.archive).map { String(format: "%02x", $0) }.joined(),
                requiredModelNames: source.requiredModelNames,
                vocabularyFile: source.vocabularyFile,
                displayName: source.displayName,
                humanReadableName: source.humanReadableName,
                languageSupport: source.languageSupport,
                supportedLanguageCodes: source.supportedLanguageCodes,
                downloadSize: source.downloadSize,
                cardDescription: source.cardDescription,
                performanceRatings: source.performanceRatings
            )
        }

        func install(progress: @escaping @Sendable (ModelPreparationProgress) -> Void = { _ in }) async throws -> URL {
            try await ParakeetArchiveDownloader.ensurePresent(descriptor: self.descriptor, in: self.models, progressHandler: progress, transport: { _, progress in
                try self.transport(progress)
            })
        }

        func transport(_ progress: @Sendable (Int64, Int64) -> Void) throws -> (URL, URLResponse) {
            let file = self.base.appendingPathComponent("download-" + UUID().uuidString)
            try self.archive.write(to: file)
            progress(Int64(self.archive.count / 2), -1)
            progress(Int64(self.archive.count), Int64(self.archive.count))
            let url = try XCTUnwrap(self.descriptor.archiveURL)
            return try (file, XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }

        func assertPreservedSiblingsAndNoStage(file: StaticString = #filePath, line: UInt = #line) throws {
            for name in Self.siblingNames {
                XCTAssertEqual(try String(contentsOf: self.models.appendingPathComponent("\(name)/keep"), encoding: .utf8), name, file: file, line: line)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: self.models.path).filter { $0.hasSuffix(".staging") }, [], file: file, line: line)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: self.base.path).filter { $0.hasPrefix("download-") }, [], file: file, line: line)
        }

        func cleanup() { try? FileManager.default.removeItem(at: self.base) }

        private static let siblingNames = ["parakeet-tdt-0.6b-v2-coreml", "cohere-asr-v2-nano-coreml", "parakeet-eou-streaming"]

        static func tar(_ entries: [Entry]) -> Data {
            var archive = Data()
            for entry in entries {
                var header = [UInt8](repeating: 0, count: 512)
                for (offset, byte) in entry.path.utf8.prefix(100).enumerated() {
                    header[offset] = byte
                }
                let size = String(format: "%011o", entry.data.count)
                for (offset, byte) in size.utf8.enumerated() {
                    header[124 + offset] = byte
                }
                for offset in 148..<156 {
                    header[offset] = 32
                }
                header[156] = entry.type
                let checksum = String(format: "%06o", header.reduce(0) { $0 + Int($1) })
                for (offset, byte) in checksum.utf8.enumerated() {
                    header[148 + offset] = byte
                }
                header[154] = 0; header[155] = 32
                archive.append(contentsOf: header)
                archive.append(entry.data)
                archive.append(Data(repeating: 0, count: (512 - entry.data.count % 512) % 512))
            }
            archive.append(Data(repeating: 0, count: 1024))
            return archive
        }
    }

    /// A Parakeet CTC 110M layout with placeholder files, next to a sibling helper model that must survive.
    private struct HelperFixture: Sendable {
        let base: URL
        let models: URL
        let descriptor: HelperModelCatalog.Descriptor
        let archive: Data
        var target: URL { self.descriptor.cacheDirectory(in: self.models) }

        init(checksum: String? = nil, extraBytes: Int64 = 0) throws {
            self.base = FileManager.default.temporaryDirectory.appendingPathComponent("HelperModelArchiveTests-" + UUID().uuidString, isDirectory: true)
            self.models = self.base.appendingPathComponent("Models", isDirectory: true)
            let sibling = self.models.appendingPathComponent(HelperModelCatalog.sileroVAD.folderName, isDirectory: true)
            try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: sibling.appendingPathComponent("keep"))
            let source = HelperModelCatalog.parakeetCTC110M
            let entries = Self.files(for: source).map { Entry(path: "\(source.folderName)/\($0)", data: Data("fixture".utf8)) }
                + [Entry(path: "\(source.folderName)/NOTICE.txt", data: Data("notice".utf8))]
            self.archive = Fixture.tar(entries)
            self.descriptor = .init(
                folderName: source.folderName,
                expectedDownloadBytes: Int64(self.archive.count) + extraBytes,
                archiveURL: source.archiveURL,
                archiveSHA256: checksum ?? SHA256.hash(data: self.archive).map { String(format: "%02x", $0) }.joined(),
                requiredModelNames: source.requiredModelNames,
                requiredFiles: source.requiredFiles
            )
        }

        static func files(for descriptor: HelperModelCatalog.Descriptor) -> [String] {
            descriptor.requiredModelNames.flatMap { name in
                ["coremldata.bin", "metadata.json", "weights/weight.bin"].map { "\(name)/\($0)" }
            } + descriptor.requiredFiles
        }

        func transport(_ calls: ProgressRecorder) -> HelperModelArchiveDownloader.Transport {
            { url, progress in
                calls.record(.preparingDownload)
                let file = self.base.appendingPathComponent("download-" + UUID().uuidString)
                try self.archive.write(to: file)
                progress(Int64(self.archive.count), Int64(self.archive.count))
                return try (file, XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
        }

        /// The folder as FluidAudio's own download left it, without a notice, plus a file the test can look for.
        func writeOlderBuildCopy(complete: Bool) throws {
            var files = Self.files(for: self.descriptor)
            if !complete { files.removeLast() }
            for file in files + ["older-build"] {
                let url = self.target.appendingPathComponent(file)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("older".utf8).write(to: url)
            }
        }

        func assertSiblingKeptAndNoStage(file: StaticString = #filePath, line: UInt = #line) throws {
            let sibling = self.models.appendingPathComponent("\(HelperModelCatalog.sileroVAD.folderName)/keep")
            XCTAssertEqual(try String(contentsOf: sibling, encoding: .utf8), "keep", file: file, line: line)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: self.models.path).filter { $0.hasSuffix(".staging") }, [], file: file, line: line)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: self.base.path).filter { $0.hasPrefix("download-") }, [], file: file, line: line)
        }

        func cleanup() { try? FileManager.default.removeItem(at: self.base) }
    }
}
