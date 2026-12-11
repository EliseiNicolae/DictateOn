import AppKit
@testable import Roger_That_Debug
import Foundation
import SwiftUI
import XCTest

@MainActor
private final class DeletionFixtureProvider: TranscriptionProvider {
    let name = "Deletion fixture"
    let isAvailable = true
    var isReady = true
    var clearCalls = 0
    var prepareCalls = 0
    var cachedFilesExist = false
    var clear: (() async throws -> Void)?
    var prepareBody: (() async throws -> Void)?
    var preparationProgressHandler: ((ModelPreparationProgress) -> Void)?

    func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {
        self.prepareCalls += 1
        self.preparationProgressHandler = progressHandler
        try await self.prepareBody?()
    }

    func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        ASRTranscriptionResult(text: "", confidence: 0)
    }

    func modelsExistOnDisk() -> Bool { self.cachedFilesExist }

    func clearCache() async throws {
        self.clearCalls += 1
        try await self.clear?()
        self.isReady = false
    }
}

@MainActor
final class VoiceModelDeletionTests: XCTestCase {
    private func makeNoHardwareController(for asr: ASRService) -> DirectCoreAudioLifecycleController {
        DirectCoreAudioLifecycleController(
            packetHandler: asr.recoveryPacketHandlerForTesting,
            inputFactory: { _, _ in throw CocoaError(.fileReadUnknown) },
            fingerprintReader: { _ in throw CocoaError(.fileReadUnknown) },
            installsHardwareListeners: false,
            deviceSnapshotReader: { _ in throw CocoaError(.fileReadUnknown) },
            deviceLivenessReader: { _ in nil },
            deviceResolver: { _ in throw CocoaError(.fileReadUnknown) },
            onFormatInvalidated: { _ in }
        )
    }

    func testBusyBackupAdmissionPreservesCapturedPCMProviderAndActivity() async throws {
        let settings = SettingsStore.shared
        let previous = settings.selectedSpeechModel
        defer { settings.selectedSpeechModel = previous }
        settings.selectedSpeechModel = .parakeetTDTv2
        let asr = ASRService()
        let original = DeletionFixtureProvider()
        let replacement = DeletionFixtureProvider()
        asr.modelProvidersForTesting[.parakeetTDTv2] = original
        asr.modelProvidersForTesting[.parakeetTDT] = replacement
        asr.isAsrReady = true
        // Never open an input, query Core Audio, or install real hardware listeners.
        let controller = self.makeNoHardwareController(for: asr)
        let samples: [Float] = [0.12, -0.24, 0.31]
        asr.configureAudioRouteRecoveryForTesting(controller: controller, devices: [], initialSamples: samples)
        let dictation = try asr.acquireExclusiveActivity(.dictation)
        let before = asr.audioRouteRecoveryStateForTesting
        XCTAssertThrowsError(try asr.beginSettingsBackupRestore()) { error in
            guard case ASRActivityError.settingsRestoreUnavailable = error else { return XCTFail("Unexpected admission error: \(error)") }
        }
        XCTAssertEqual(settings.selectedSpeechModel, .parakeetTDTv2)
        XCTAssertTrue((asr.fileTranscriptionProvider as? DeletionFixtureProvider) === original)
        XCTAssertTrue(asr.isAsrReady)
        XCTAssertEqual(asr.activeExclusiveActivity, .dictation)
        let after = asr.audioRouteRecoveryStateForTesting
        XCTAssertTrue(after.acceptingPCM)
        XCTAssertEqual(after.samples, samples)
        XCTAssertEqual(after.pending, before.pending)
        XCTAssertEqual(after.recovering, before.recovering)
        XCTAssertEqual(original.prepareCalls + replacement.prepareCalls, 0)
        XCTAssertEqual(original.clearCalls + replacement.clearCalls, 0)
        await asr.finishAudioRouteRecoveryTest()
        asr.releaseExclusiveActivity(dictation)
        let admitted = try asr.beginSettingsBackupRestore()
        XCTAssertEqual(asr.activeExclusiveActivity, .settingsRestore)
        asr.releaseExclusiveActivity(admitted)
        XCTAssertNil(asr.activeExclusiveActivity)
    }

    func testBackupReservationRejectsNewTranscriptionModelWorkAndPreview() async throws {
        let asr = ASRService()
        let selected = SettingsStore.shared.selectedSpeechModel
        let provider = DeletionFixtureProvider()
        asr.modelProvidersForTesting[selected] = provider
        asr.modelProvidersForTesting[.parakeetTDTv2] = provider
        let reservation = try asr.beginSettingsBackupRestore()
        for activity: ASRExclusiveActivity in [.dictation, .fileTranscription, .localAPI, .modelMaintenance] {
            XCTAssertThrowsError(try asr.acquireExclusiveActivity(activity))
        }
        do {
            try await asr.ensureAsrReady()
            XCTFail("Preparation must not enter while a backup is being applied")
        } catch let ASRActivityError.activityInProgress(activity) {
            XCTAssertEqual(activity, .settingsRestore)
        }
        do {
            try await asr.downloadModel(.parakeetTDTv2, progressHandler: nil)
            XCTFail("Download must not enter while a backup is being applied")
        } catch let ASRActivityError.activityInProgress(activity) {
            XCTAssertEqual(activity, .settingsRestore)
        }
        do {
            try await asr.clearModelCache(for: .parakeetTDTv2)
            XCTFail("Deletion must not enter while a backup is being applied")
        } catch {}
        asr.micStatus = .authorized
        await asr.startMicrophonePreview()
        XCTAssertFalse(asr.isMicrophonePreviewActive)
        XCTAssertFalse(asr.hasActiveModelDownload)
        XCTAssertFalse(asr.hasActiveModelPreparation)
        XCTAssertNil(asr.deletingModelID)
        XCTAssertEqual(provider.prepareCalls, 0)
        XCTAssertEqual(provider.clearCalls, 0)
        XCTAssertEqual(SettingsStore.shared.selectedSpeechModel, selected)
        XCTAssertEqual(asr.activeExclusiveActivity, .settingsRestore)
        asr.releaseExclusiveActivity(reservation)
        XCTAssertNil(asr.activeExclusiveActivity)
        let retry = try asr.beginSettingsBackupRestore()
        asr.releaseExclusiveActivity(retry)
    }

    func testSynchronousBackupResetPrecedesQueuedPostImportAdmission() async throws {
        let settings = SettingsStore.shared
        let previous = settings.selectedSpeechModel
        defer { settings.selectedSpeechModel = previous }
        settings.selectedSpeechModel = .parakeetTDT
        let asr = ASRService()
        asr.configureAudioRouteRecoveryForTesting(
            controller: self.makeNoHardwareController(for: asr), devices: [], initialSamples: []
        )
        await asr.finishAudioRouteRecoveryTest()
        // Provider construction is metadata-only; no preparation or model load.
        let retired = try XCTUnwrap(asr.fileTranscriptionProvider as? FluidAudioProvider)
        asr.isAsrReady = true
        let reservation = try asr.beginSettingsBackupRestore()
        settings.selectedSpeechModel = .parakeetTDTv2
        // Mirrors the unchanged-idle import tail: synchronous invalidation,
        // UI event/queued caller, then lease release, with no intervening await.
        asr.handleSettingsBackupDidRestore()
        XCTAssertTrue(asr.isAsrReady, "The held reservation defers retirement until release")
        XCTAssertEqual(asr.activeExclusiveActivity, .settingsRestore)
        let queuedCaller = Task { @MainActor in
            XCTAssertFalse(asr.isAsrReady, "A queued caller must never see old ready state after import admission releases")
            XCTAssertFalse((asr.fileTranscriptionProvider as? FluidAudioProvider) === retired, "The old cached provider must be retired before the caller runs")
            do {
                let next = try asr.acquireExclusiveActivity(.dictation)
                asr.releaseExclusiveActivity(next)
            } catch let ASRActivityError.activityInProgress(activity) {
                XCTAssertEqual(activity, .modelMaintenance, "The bounded model reset may still own admission")
            } catch { XCTFail("Unexpected queued admission error: \(error)") }
        }
        asr.releaseExclusiveActivity(reservation)
        XCTAssertFalse(asr.isAsrReady)
        XCTAssertFalse((asr.fileTranscriptionProvider as? FluidAudioProvider) === retired)
        // Cache-existence checks use a fake and never prepare/load actual models.
        let replacement = DeletionFixtureProvider()
        asr.modelProvidersForTesting[.parakeetTDTv2] = replacement
        await queuedCaller.value
        await asr.finishAudioRouteRecoveryTest()
        let deadline = ContinuousClock.now + .seconds(3)
        while asr.activeExclusiveActivity != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertNil(asr.activeExclusiveActivity)
        XCTAssertEqual(replacement.prepareCalls, 0)
        XCTAssertEqual(replacement.clearCalls, 0)
        let retry = try asr.beginSettingsBackupRestore()
        asr.releaseExclusiveActivity(retry)
    }

    func testActiveDownloadRejectsBackupWithoutCancellingOrChangingIt() async throws {
        let asr = ASRService()
        let selected = SettingsStore.shared.selectedSpeechModel
        let provider = DeletionFixtureProvider()
        asr.modelProvidersForTesting[.parakeetTDTv2] = provider
        provider.prepareBody = {
            XCTAssertTrue(asr.hasActiveModelDownload)
            XCTAssertThrowsError(try asr.beginSettingsBackupRestore())
            XCTAssertNil(asr.activeExclusiveActivity)
            XCTAssertTrue(asr.hasActiveModelDownload)
            XCTAssertFalse(asr.isCancellingModelDownload)
            XCTAssertEqual(SettingsStore.shared.selectedSpeechModel, selected)
        }
        try await asr.downloadModel(.parakeetTDTv2, progressHandler: nil)
        XCTAssertEqual(provider.prepareCalls, 1)
        XCTAssertEqual(provider.clearCalls, 0)
        provider.prepareBody = nil
        let retry = try asr.beginSettingsBackupRestore()
        asr.releaseExclusiveActivity(retry)
    }

    func testActivePreparationRejectsBackupWithoutCancellingIt() async throws {
        let settings = SettingsStore.shared
        let previous = settings.selectedSpeechModel
        defer { settings.selectedSpeechModel = previous }
        settings.selectedSpeechModel = .parakeetTDTv2
        let asr = ASRService()
        let provider = DeletionFixtureProvider()
        asr.modelProvidersForTesting[.parakeetTDTv2] = provider
        provider.prepareBody = {
            XCTAssertTrue(asr.hasActiveModelPreparation)
            XCTAssertThrowsError(try asr.beginSettingsBackupRestore())
            XCTAssertNil(asr.activeExclusiveActivity)
            XCTAssertTrue(asr.hasActiveModelPreparation)
            XCTAssertFalse(asr.isCancellingModelPreparation)
            throw CocoaError(.fileReadUnknown)
        }
        do { try await asr.ensureAsrReady() } catch {}
        XCTAssertEqual(provider.prepareCalls, 1)
        XCTAssertEqual(provider.clearCalls, 0)
        provider.prepareBody = nil
        let retry = try asr.beginSettingsBackupRestore()
        asr.releaseExclusiveActivity(retry)
    }

    func testCompletedProviderResetDoesNotPermanentlyBlockBackupImport() async throws {
        let settings = SettingsStore.shared
        let previous = settings.selectedSpeechModel
        defer { settings.selectedSpeechModel = previous }
        settings.selectedSpeechModel = .parakeetTDTv2
        let asr = ASRService()
        let provider = DeletionFixtureProvider()
        asr.modelProvidersForTesting[.parakeetTDTv2] = provider
        asr.resetTranscriptionProvider()
        XCTAssertThrowsError(try asr.beginSettingsBackupRestore())
        let deadline = ContinuousClock.now + .seconds(3)
        while asr.activeExclusiveActivity != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertNil(asr.activeExclusiveActivity)
        // Give the independent executor drain its actor turn; no ensureAsrReady
        // call is allowed to hide a stale completed reset handle in this regression.
        var reservation: ASRActivityLease?
        while reservation == nil, ContinuousClock.now < deadline {
            reservation = try? asr.beginSettingsBackupRestore()
            if reservation == nil { try await Task.sleep(for: .milliseconds(1)) }
        }
        let admitted = try XCTUnwrap(reservation)
        asr.releaseExclusiveActivity(admitted)
        XCTAssertEqual(provider.prepareCalls, 0)
        XCTAssertEqual(provider.clearCalls, 0)
        XCTAssertEqual(settings.selectedSpeechModel, .parakeetTDTv2)
    }

    func testCancelledBackupAdmissionNeverAcquiresAnActivity() async throws {
        let asr = ASRService()
        let cancelled = Task { () throws -> ASRActivityLease in
            withUnsafeCurrentTask { $0?.cancel() }
            return try asr.beginSettingsBackupRestore()
        }
        do { _ = try await cancelled.value; XCTFail("Cancelled imports must not reserve activity") } catch is CancellationError {}
        XCTAssertNil(asr.activeExclusiveActivity)
        let retry = try asr.beginSettingsBackupRestore()
        asr.releaseExclusiveActivity(retry)
    }

    func testCancelledDownloadKeepsCleanupFailureAndDoesNotClearPublishedCache() async throws {
        let selected = SettingsStore.shared.selectedSpeechModel
        let retained = FileManager.default.temporaryDirectory.appendingPathComponent("retained-download-stage")
        let asr = ASRService()
        let provider = DeletionFixtureProvider()
        provider.cachedFilesExist = true
        provider.prepareBody = {
            withUnsafeCurrentTask { $0?.cancel() }
            throw ParakeetArchiveDownloader.DownloadError.cleanupFailed(retained)
        }
        asr.modelProvidersForTesting[.parakeetTDTv2] = provider
        do {
            try await asr.downloadModel(.parakeetTDTv2, progressHandler: nil)
            XCTFail("The retained cleanup path must reach the caller")
        } catch let error as ParakeetArchiveDownloader.DownloadError {
            guard case let .cleanupFailed(path) = error else { return XCTFail("Unexpected archive failure") }
            XCTAssertEqual(path, retained)
        }
        XCTAssertEqual(provider.clearCalls, 0)
        XCTAssertEqual(provider.prepareCalls, 1)
        XCTAssertEqual(SettingsStore.shared.selectedSpeechModel, selected)
        XCTAssertFalse(asr.hasActiveModelDownload)
        XCTAssertFalse(asr.isCancellingModelDownload)
        XCTAssertNil(asr.downloadingModelId)
    }

    func testPreparationCleanupFailureSkipsDestructiveRetryEvenWhenCancelled() async throws {
        guard SettingsStore.SpeechModel.availableModels.contains(.parakeetTDT) else {
            throw XCTSkip("Parakeet preparation requires an Apple Silicon Mac")
        }
        let settings = SettingsStore.shared
        let previous = settings.selectedSpeechModel
        defer { settings.selectedSpeechModel = previous }
        settings.selectedSpeechModel = .parakeetTDT
        let retained = FileManager.default.temporaryDirectory.appendingPathComponent("retained-preparation-stage")
        for cancelled in [false, true] {
            for cached in [false, true] {
                let asr = ASRService()
                let provider = DeletionFixtureProvider()
                provider.cachedFilesExist = cached
                provider.prepareBody = {
                    if cancelled { withUnsafeCurrentTask { $0?.cancel() } }
                    throw ParakeetArchiveDownloader.DownloadError.cleanupFailed(retained)
                }
                asr.modelProvidersForTesting[.parakeetTDT] = provider
                do {
                    try await asr.ensureAsrReady()
                    XCTFail("The retained cleanup path must reach the caller")
                } catch let error as ParakeetArchiveDownloader.DownloadError {
                    guard case let .cleanupFailed(path) = error else { return XCTFail("Unexpected archive failure") }
                    XCTAssertEqual(path, retained)
                }
                XCTAssertEqual(provider.prepareCalls, 1)
                XCTAssertEqual(provider.clearCalls, 0, "A staging failure must preserve published model files")
                XCTAssertFalse(asr.isAsrReady)
                XCTAssertFalse(asr.hasActiveModelPreparation)
                XCTAssertFalse(asr.isCancellingModelPreparation)
                XCTAssertFalse(asr.isDownloadingModel)
                XCTAssertFalse(asr.isLoadingModel)
            }
        }
    }

    func testRestoredSelectionRetiresReadyModelOnlyAfterActiveWorkFinishes() async throws {
        let settings = SettingsStore.shared
        let previous = settings.selectedSpeechModel
        defer { settings.selectedSpeechModel = previous }
        for model: SettingsStore.SpeechModel in [.parakeetTDTv2, .cohereV2Nano] {
            settings.selectedSpeechModel = .parakeetTDT
            let asr = ASRService()
            let old = DeletionFixtureProvider()
            let restored = DeletionFixtureProvider()
            asr.modelProvidersForTesting[.parakeetTDT] = old
            asr.modelProvidersForTesting[model] = restored
            asr.isAsrReady = true
            let lease = try asr.acquireExclusiveActivity(.dictation)
            settings.selectedSpeechModel = model
            asr.handleSettingsBackupDidRestore()
            XCTAssertTrue(asr.isAsrReady, "Restoring settings must not interrupt active dictation")
            XCTAssertEqual(asr.activeExclusiveActivity, .dictation)
            XCTAssertEqual(old.clearCalls, 0)
            XCTAssertEqual(restored.prepareCalls, 0)
            await asr.finishAudioRouteRecoveryTest()
            asr.releaseExclusiveActivity(lease)
            XCTAssertFalse(asr.isAsrReady, "The old ready model must be retired before the next dictation")
            XCTAssertEqual(settings.selectedSpeechModel, model)
            XCTAssertEqual(old.clearCalls, 0, "Restoring settings must retain downloaded files")
            let deadline = Date().addingTimeInterval(2)
            while asr.activeExclusiveActivity != nil, Date() < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertNil(asr.activeExclusiveActivity)
        }
    }

    func testModelDownloadsKeepActiveSelectionAndRejectCompetingDeletion() async throws {
        let settings = SettingsStore.shared
        let previous = settings.selectedSpeechModel
        defer { settings.selectedSpeechModel = previous }
        settings.selectedSpeechModel = .parakeetTDT
        for model: SettingsStore.SpeechModel in [.parakeetTDTv2, .cohereV2Nano] {
            let asr = ASRService()
            let target = DeletionFixtureProvider()
            let active = DeletionFixtureProvider()
            asr.isAsrReady = true
            asr.modelProvidersForTesting[model] = target
            asr.modelProvidersForTesting[.parakeetTDT] = active
            target.prepareBody = {
                XCTAssertEqual(asr.downloadingModelId, model.id)
                XCTAssertEqual(settings.selectedSpeechModel, .parakeetTDT)
                do {
                    try await asr.clearModelCache(for: model)
                    XCTFail("A model being downloaded must not be deleted")
                } catch {}
                XCTAssertTrue(asr.hasActiveModelDownload)
            }
            try await asr.downloadModel(model, progressHandler: nil)
            XCTAssertEqual(target.prepareCalls, 1)
            XCTAssertEqual(active.prepareCalls, 0)
            XCTAssertEqual(active.clearCalls, 0)
            XCTAssertTrue(active.isReady)
            XCTAssertTrue(asr.isAsrReady)
            XCTAssertEqual(settings.selectedSpeechModel, .parakeetTDT)
            XCTAssertFalse(asr.hasActiveModelDownload)
            XCTAssertNil(asr.downloadingModelId)
            target.prepareBody = nil
        }
    }

    func testFailedAndCancelledDownloadsReleaseAdmission() async throws {
        let selected = SettingsStore.shared.selectedSpeechModel
        for model: SettingsStore.SpeechModel in [.parakeetTDTv2, .cohereV2Nano] {
            let asr = ASRService()
            let provider = DeletionFixtureProvider()
            asr.modelProvidersForTesting[model] = provider
            for cancelled in [false, true] {
                provider.prepareBody = {
                    if cancelled { throw CancellationError() }
                    throw URLError(.notConnectedToInternet)
                }
                do {
                    try await asr.downloadModel(model, progressHandler: nil)
                    XCTFail("Failure must reach the caller")
                } catch {}
                XCTAssertEqual(SettingsStore.shared.selectedSpeechModel, selected)
                XCTAssertFalse(asr.hasActiveModelDownload)
                XCTAssertNil(asr.downloadingModelId)
                XCTAssertFalse(asr.isCancellingModelDownload)
            }
            provider.prepareBody = nil
            try await asr.downloadModel(model, progressHandler: nil)
            XCTAssertEqual(provider.prepareCalls, 3)
        }
    }

    func testInactiveDeletionRemovesOnlyTargetAndKeepsSelection() async throws {
        #if arch(arm64)
        let settings = SettingsStore.shared
        let previous = settings.selectedSpeechModel
        defer { settings.selectedSpeechModel = previous }
        settings.selectedSpeechModel = .parakeetTDT
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = ParakeetSpeechModelCatalog.v2.cacheDirectory(in: directory)
        let sibling = ParakeetSpeechModelCatalog.v3.cacheDirectory(in: directory)
        for folder in [target, sibling] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data([1]).write(to: target.appendingPathComponent("parakeet_vocab.json"))
        try Data([2]).write(to: sibling.appendingPathComponent("parakeet_vocab.json"))
        let active = DeletionFixtureProvider()
        let asr = ASRService()
        asr.isAsrReady = true
        asr.modelProvidersForTesting[.parakeetTDT] = active
        let deleting = FluidAudioProvider(modelOverride: .parakeetTDTv2, configureWordBoosting: false)
        deleting.modelCacheRootForTesting = directory
        asr.modelProvidersForTesting[.parakeetTDTv2] = deleting
        try await asr.clearModelCache(for: .parakeetTDTv2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(try Data(contentsOf: sibling.appendingPathComponent("parakeet_vocab.json")), Data([2]))
        XCTAssertEqual(settings.selectedSpeechModel, .parakeetTDT)
        XCTAssertTrue(asr.isAsrReady)
        XCTAssertTrue(active.isReady)
        XCTAssertEqual(active.clearCalls, 0)
        XCTAssertNil(asr.deletingModelID)
        XCTAssertNil(asr.activeExclusiveActivity)
        // Repeated deletion is safe and does not remove the sibling.
        try await asr.clearModelCache(for: .parakeetTDTv2)
        XCTAssertEqual(try Data(contentsOf: sibling.appendingPathComponent("parakeet_vocab.json")), Data([2]))
        #endif
    }

    func testActiveDeletionUsesCurrentProviderAndBlocksCompetingWork() async throws {
        let settings = SettingsStore.shared
        let previous = settings.selectedSpeechModel
        defer { settings.selectedSpeechModel = previous }
        settings.selectedSpeechModel = .parakeetTDT
        let asr = ASRService()
        let provider = DeletionFixtureProvider()
        asr.modelProvidersForTesting[.parakeetTDT] = provider
        asr.isAsrReady = true
        provider.clear = {
            XCTAssertEqual(asr.deletingModelID, SettingsStore.SpeechModel.parakeetTDT.id)
            XCTAssertEqual(asr.activeExclusiveActivity, .modelMaintenance)
            XCTAssertFalse(asr.isAsrReady)
            do {
                try await asr.downloadModel(.parakeetTDTv2, progressHandler: nil)
                XCTFail("Download must not start during deletion")
            } catch {}
            do {
                try await asr.ensureAsrReady()
                XCTFail("Preparation must not start during deletion")
            } catch {}
            do {
                try await asr.clearModelCache(for: .parakeetTDTv2)
                XCTFail("A second deletion must not start")
            } catch {}
            XCTAssertFalse(asr.hasActiveModelDownload)
            XCTAssertFalse(asr.hasActiveModelPreparation)
        }
        try await asr.clearModelCache()
        XCTAssertEqual(provider.clearCalls, 1)
        XCTAssertFalse(provider.isReady)
        XCTAssertEqual(provider.prepareCalls, 0)
        XCTAssertFalse(asr.isAsrReady)
        XCTAssertEqual(settings.selectedSpeechModel, .parakeetTDT)
        XCTAssertNil(asr.deletingModelID)
        provider.clear = nil
    }

    func testFailureAndBusyActivityDoNotChangeSelectionOrLeaveDeletionBlocked() async throws {
        let asr = ASRService()
        let provider = DeletionFixtureProvider()
        let selected = SettingsStore.shared.selectedSpeechModel
        asr.modelProvidersForTesting[.parakeetTDTv2] = provider
        let lease = try asr.acquireExclusiveActivity(.dictation)
        do {
            try await asr.clearModelCache(for: .parakeetTDTv2)
            XCTFail("Deletion must not interrupt dictation")
        } catch {}
        XCTAssertEqual(provider.clearCalls, 0)
        XCTAssertEqual(asr.activeExclusiveActivity, .dictation)
        asr.releaseExclusiveActivity(lease)
        provider.clear = { throw CocoaError(.fileWriteNoPermission) }
        do {
            try await asr.clearModelCache(for: .parakeetTDTv2)
            XCTFail("Deletion failures must reach the caller")
        } catch {
            XCTAssertEqual((error as NSError).code, CocoaError.fileWriteNoPermission.rawValue)
        }
        XCTAssertEqual(SettingsStore.shared.selectedSpeechModel, selected)
        XCTAssertNil(asr.deletingModelID)
        provider.clear = nil
        try await asr.clearModelCache(for: .parakeetTDTv2)
        XCTAssertEqual(provider.clearCalls, 2)
    }

    func testDownloadInProgressRejectsDeletionWithoutCancellingDownload() async throws {
        let asr = ASRService()
        let provider = DeletionFixtureProvider()
        asr.modelProvidersForTesting[.parakeetTDTv2] = provider
        provider.prepareBody = {
            XCTAssertTrue(asr.hasActiveModelDownload)
            do {
                try await asr.clearModelCache(for: .parakeetTDTv2)
                XCTFail("Deletion must not remove a downloading model")
            } catch {}
            XCTAssertTrue(asr.hasActiveModelDownload)
            XCTAssertFalse(asr.isCancellingModelDownload)
            XCTAssertNil(asr.deletingModelID)
        }
        try await asr.downloadModel(.parakeetTDTv2, progressHandler: nil)
        XCTAssertEqual(provider.prepareCalls, 1)
        XCTAssertEqual(provider.clearCalls, 0)
        XCTAssertFalse(asr.hasActiveModelDownload)
        provider.prepareBody = nil
    }

    func testPreparationInProgressRejectsDeletion() async throws {
        let settings = SettingsStore.shared
        let previous = settings.selectedSpeechModel
        defer { settings.selectedSpeechModel = previous }
        settings.selectedSpeechModel = .parakeetTDTv2
        let asr = ASRService()
        let provider = DeletionFixtureProvider()
        asr.modelProvidersForTesting[.parakeetTDTv2] = provider
        provider.prepareBody = {
            XCTAssertTrue(asr.hasActiveModelPreparation)
            do {
                try await asr.clearModelCache(for: .parakeetTDTv2)
                XCTFail("Deletion must not interrupt model preparation")
            } catch {}
            XCTAssertTrue(asr.hasActiveModelPreparation)
            XCTAssertFalse(asr.isCancellingModelPreparation)
            throw CocoaError(.fileReadUnknown)
        }
        do { try await asr.ensureAsrReady() } catch {}
        XCTAssertEqual(provider.prepareCalls, 1)
        XCTAssertEqual(provider.clearCalls, 0)
        XCTAssertFalse(asr.hasActiveModelPreparation)
        provider.prepareBody = nil
    }

    func testCancelledDeletionDoesNotTouchFilesOrLeaveBusyState() async throws {
        let asr = ASRService()
        let provider = DeletionFixtureProvider()
        asr.modelProvidersForTesting[.parakeetTDTv2] = provider
        let task = Task { try await asr.clearModelCache(for: .parakeetTDTv2) }
        task.cancel()
        do {
            try await task.value
            XCTFail("A cancelled request must not delete anything")
        } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(provider.clearCalls, 0)
        XCTAssertNil(asr.deletingModelID)
        XCTAssertNil(asr.activeExclusiveActivity)
    }

    func testLoadCancellationRetainsAtomicallyPublishedModels() {
        #if arch(arm64)
        for model: SettingsStore.SpeechModel in [.parakeetTDTv2, .parakeetTDT] {
            let provider = FluidAudioProvider(modelOverride: model, configureWordBoosting: false)
            XCTAssertFalse(
                provider.shouldClearCacheAfterCancellation,
                "The archive downloader owns staging cleanup; cancellation during Core ML loading must retain a verified publication"
            )
            XCTAssertEqual(provider.modelsExistOnDisk(), model.isInstalled)
        }
        #endif
    }

    func testStaleCancelledDownloadProgressCannotReplaceRetryProgress() async throws {
        let settings = SettingsStore.shared
        let selected = settings.selectedSpeechModel
        defer { settings.selectedSpeechModel = selected }
        settings.selectedSpeechModel = .parakeetTDTv2
        let asr = ASRService()
        let provider = DeletionFixtureProvider()
        provider.cachedFilesExist = true
        asr.modelProvidersForTesting[.parakeetTDT] = provider
        provider.prepareBody = { throw CancellationError() }
        do { try await asr.downloadModel(.parakeetTDT, progressHandler: nil); XCTFail("First download cancels") } catch is CancellationError {}
        let stale = provider.preparationProgressHandler
        provider.prepareBody = {
            stale?(.downloading(0.97))
            for _ in 0..<4 {
                await Task.yield()
            }
            XCTAssertNil(asr.downloadProgress, "An old operation must not update the new progress")
            provider.preparationProgressHandler?(.downloading(0.25))
            for _ in 0..<4 {
                await Task.yield()
            }
            XCTAssertEqual(asr.downloadProgress, 0.25)
        }
        try await asr.downloadModel(.parakeetTDT, progressHandler: nil)
        XCTAssertNil(asr.downloadProgress)
        XCTAssertEqual(provider.clearCalls, 0)
        XCTAssertEqual(settings.selectedSpeechModel, .parakeetTDTv2)
        XCTAssertNil(asr.activeExclusiveActivity)
    }
}
