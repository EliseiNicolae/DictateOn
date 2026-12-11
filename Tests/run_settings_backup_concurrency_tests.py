#!/usr/bin/env python3
"""Test source-extracted backup methods with bounded real-actor dependency probes.

No production defaults, disk stores, UI, hardware, or network are used.
--ref REF --expect-overlap-gap reproduces a historical overlapping snapshot gap.
Normal execution needs only the current source, including its single-flight gate.
"""

import argparse
import os
from pathlib import Path
import subprocess
import tempfile


def declaration(source: str, marker: str) -> str:
    start = source.index(marker)
    brace = source.index("{", start)
    depth, end = 1, brace + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref")
    probes = parser.add_mutually_exclusive_group()
    probes.add_argument("--expect-overlap-gap", action="store_true")
    probes.add_argument("--expect-active-work-gap", action="store_true")
    args = parser.parse_args()
    repo = Path(__file__).resolve().parent.parent
    selected = subprocess.check_output(["xcode-select", "-p"], text=True, timeout=10).strip()
    developer_dir = os.environ.get("DEVELOPER_DIR", selected)
    if not (Path(developer_dir) / "Platforms/MacOSX.platform").is_dir():
        raise SystemExit("Set DEVELOPER_DIR to a full installed Xcode before running this test.")
    environment = dict(os.environ, DEVELOPER_DIR=developer_dir)
    source_path = "Sources/Fluid/Persistence/BackupService.swift"
    source = (
        subprocess.check_output(["git", "show", f"{args.ref}:{source_path}"], cwd=repo, text=True, timeout=10)
        if args.ref else (repo / source_path).read_text()
    )
    members = "\n".join(declaration(source, marker) for marker in (
        "    func makeBackupDocument() async throws -> AppBackupDocument",
        "    func restore(_ document: AppBackupDocument) async throws",
        "    private func validate(_ document: AppBackupDocument)",
    ))
    if "private var operationInProgress" in source:
        # Extract the actual gate storage and admission method, never a mirrored gate.
        gate_line = next(line for line in source.splitlines() if "private var operationInProgress" in line)
        members = gate_line + "\n" + declaration(source, "    private func beginOperation()") + "\n" + members
    errors = declaration(source, "enum BackupServiceError:")
    schema = declaration(source, "struct BackupFileVersion:")
    asr_source = (repo / "Sources/Fluid/Services/ASRService.swift").read_text()
    asr_admission = declaration(asr_source, "    func beginSettingsBackupRestore()")
    asr_activity = declaration(asr_source, "enum ASRExclusiveActivity:")
    asr_error = declaration(asr_source, "enum ASRActivityError:")
    asr_release = declaration(asr_source, "    func releaseExclusiveActivity(")
    asr_restore = declaration(asr_source, "    func handleSettingsBackupDidRestore()")
    swift = r'''
import Foundation
SCHEMA
ERRORS
struct Payload: Codable {
    var owner: String
    var dictationLanguage: String? = nil
}
struct AppBackupDocument {
    var schemaVersion: BackupFileVersion = .current
    var appVersion = "fixture"
    var exportedAt = Date()
    var settings: Payload
    var pronunciationProfiles: [String]?
}
@MainActor final class SettingsStore {
    static let shared = SettingsStore()
    var owner = "original"
    var dictationLanguage = "en"
    func makeBackupPayload() -> Payload {
        .init(owner: owner, dictationLanguage: dictationLanguage)
    }
    func restore(from payload: Payload) {
        owner = payload.owner
        if let language = payload.dictationLanguage { dictationLanguage = language }
    }
}
actor Gate {
    var entered = false
    var continuation: CheckedContinuation<Void, Never>?
    func pause() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
enum ProbeFailure: Error { case storage }
actor PronunciationDictionaryStore {
    static let shared = PronunciationDictionaryStore()
    var profiles = ["original"]
    var reject = false
    var exportGate: Gate?
    var restoreGate: Gate?
    var snapshots = 0, replacements = 0
    func setup(reject: Bool = false, exportGate: Gate? = nil, restoreGate: Gate? = nil) {
        profiles = ["original"]; self.reject = reject
        self.exportGate = exportGate; self.restoreGate = restoreGate
        snapshots = 0; replacements = 0
    }
    func allProfiles() async -> [String] {
        snapshots += 1
        let snapshot = profiles
        if let gate = exportGate { exportGate = nil; await gate.pause() }
        return snapshot
    }
    func replaceAllProfiles(_ profiles: [String]) async throws {
        replacements += 1
        if let gate = restoreGate { restoreGate = nil; await gate.pause() }
        if reject { throw ProbeFailure.storage }
        self.profiles = profiles
    }
    func ordinaryEdit(_ profiles: [String]) { self.profiles = profiles }
    func state() -> ([String], Int, Int) { (profiles, snapshots, replacements) }
}
@MainActor final class NotificationCenter {
    static let `default` = NotificationCenter()
    var snapshots: [String] = []
    var onPost: (() -> Void)?
    enum Name { case settingsBackupDidRestore }
    func post(name: Name, object: Any?) {
        snapshots.append(SettingsStore.shared.owner)
        onPost?()
    }
}
ASR_ACTIVITY
ASR_ERROR
struct ASRActivityLease: Equatable { let id: UUID; let activity: ASRExclusiveActivity }
@MainActor final class HandoffProbe { var isRecovering = false }
@MainActor final class ASRService {
    var isTerminating = false
    var activeActivityLease: ASRActivityLease?
    var activeExclusiveActivity: ASRExclusiveActivity?
    var isRunning = false, isStarting = false, isStoppingFinalTranscription = false
    let recordingBufferHandoffGate = HandoffProbe()
    var isMicrophonePreviewRequested = false, isMicrophonePreviewActive = false
    var hasActiveModelDownload = false, hasActiveModelPreparation = false
    var deletingModelID: String?, providerResetDrain: UUID?
    var isCancellingModelPreparation = false, isCancellingModelDownload = false
    var isAsrReady = true, isDownloadingModel = false, isLoadingModel = false
    var admissions = 0
    var releases: Int { DictionaryAudioLearningService.shared.activityEnds }
    var providerResetPending = false
    var completedResets = 0, recoveryRequests = 0
    ASR_ADMISSION
    func acquireExclusiveActivity(_ activity: ASRExclusiveActivity) throws -> ASRActivityLease {
        guard activeActivityLease == nil else { throw ASRActivityError.activityInProgress(activeExclusiveActivity!) }
        let lease = ASRActivityLease(id: UUID(), activity: activity)
        activeActivityLease = lease; activeExclusiveActivity = activity; admissions += 1; return lease
    }
    ASR_RELEASE
    ASR_RESTORE
    func resetTranscriptionProvider() {
        if activeActivityLease != nil { providerResetPending = true; return }
        isAsrReady = false; completedResets += 1
    }
    func scheduleAudioRouteRecovery(reason: String, requiresIdlePrewarm: Bool, reconcilesInputSelection: Bool) {
        recoveryRequests += 1
    }
}
@MainActor final class DictionaryAudioLearningService {
    static let shared = DictionaryAudioLearningService()
    var activityEnds = 0
    func activityDidEnd() { activityEnds += 1 }
}
@MainActor final class SpeechModelInstallationSnapshot {
    static let shared = SpeechModelInstallationSnapshot()
    func refresh() {}
}
@MainActor final class AppServices {
    static let shared = AppServices()
    var asr = ASRService()
}
@MainActor final class BackupService {
MEMBERS
}
@MainActor var assertions = 0
@MainActor func expect(_ condition: Bool, _ message: String) {
    assertions += 1
    if !condition { fatalError("FAIL: " + message) }
}
@MainActor func busy(_ work: () async throws -> Void) async {
    do { try await work(); fatalError("Expected busy rejection") }
    catch BackupServiceError.operationInProgress {
        expect(BackupServiceError.operationInProgress.localizedDescription.contains("already running"), "busy error tells user to retry")
    } catch { fatalError("Wrong busy error: \(error)") }
}
@MainActor func reset(exportGate: Gate? = nil, restoreGate: Gate? = nil) async {
    AppServices.shared.asr = ASRService()
    DictionaryAudioLearningService.shared.activityEnds = 0
    SettingsStore.shared.owner = "original"
    SettingsStore.shared.dictationLanguage = "en"
    NotificationCenter.default.snapshots = []; NotificationCenter.default.onPost = nil
    await PronunciationDictionaryStore.shared.setup(exportGate: exportGate, restoreGate: restoreGate)
}
func awaitGate(_ gate: Gate) async {
    let deadline = ContinuousClock.now + .seconds(3)
    while !(await gate.entered) {
        if ContinuousClock.now > deadline { fatalError("Timed out waiting for actor gate") }
        try? await Task.sleep(for: .milliseconds(1))
    }
}
@MainActor func document(_ owner: String) -> AppBackupDocument {
    .init(settings: .init(owner: owner),
          pronunciationProfiles: [owner])
}
@main struct Run {
    @MainActor static func main() async throws {
        let service = BackupService()
        // Export suspended after obtaining old pronunciation; concurrent import used
        // to make the eventual settings snapshot belong to a different backup.
        let exportGate = Gate()
        await reset(exportGate: exportGate)
        let firstExport = Task { try await service.makeBackupDocument() }
        await awaitGate(exportGate)
        OVERLAP_ACTION
        await exportGate.release()
        let snapshot = try await firstExport.value
        OVERLAP_ASSERTION
        CURRENT_TESTS
    }
}
'''.replace("SCHEMA", schema).replace("ERRORS", errors).replace("MEMBERS", members).replace("ASR_ACTIVITY", asr_activity).replace("ASR_ERROR", asr_error).replace("ASR_ADMISSION", asr_admission).replace("ASR_RELEASE", asr_release).replace("ASR_RESTORE", asr_restore)

    if args.expect_active_work_gap:
        swift = swift[:swift.index("@main struct Run")] + r'''
@main struct Run {
    @MainActor static func main() async throws {
        let service = BackupService()
        await reset()
        let asr = AppServices.shared.asr
        asr.isRunning = true
        let dictation = try asr.acquireExclusiveActivity(.dictation)
        try await service.restore(document("changed-during-dictation"))
        let state = await PronunciationDictionaryStore.shared.state()
        expect(SettingsStore.shared.owner == "changed-during-dictation" && state.0 == ["changed-during-dictation"], "historical restore changes settings/profiles during dictation")
        expect(NotificationCenter.default.snapshots.count == 1, "historical restore publishes restore callbacks while recording")
        expect(asr.activeActivityLease == dictation && asr.isRunning, "the ongoing dictation did not release its lease before the restore")
        print("REPRODUCED: backup changes settings/profiles and posts restore callbacks while dictation still owns its recording lease")
    }
}
'''
    elif args.expect_overlap_gap:
        # Historical enum lacks the busy case, so remove the current-only helper.
        start = swift.index("@MainActor func busy(")
        end = swift.index("@MainActor func reset(", start)
        swift = swift[:start] + swift[end:]
        swift = swift.replace("OVERLAP_ACTION", 'try await service.restore(document("B"))')
        swift = swift.replace("OVERLAP_ASSERTION", r'''
        expect(snapshot.pronunciationProfiles == ["original"] && snapshot.settings.owner == "B", "historical export/import overlap must expose mixed snapshot")
        print("REPRODUCED: old pronunciation + new settings from overlapping export/import")
''')
        swift = swift.replace("CURRENT_TESTS", 'print("Historical overlap probe completed")')
    else:
        swift = swift.replace("OVERLAP_ACTION", r'''
        await busy { try await service.restore(document("B")) }
        await busy { _ = try await service.makeBackupDocument() }
        let during = await PronunciationDictionaryStore.shared.state()
        expect(during.2 == 0 && during.1 == 1, "rejected overlap cannot enter profile writer/second snapshot")
        expect(SettingsStore.shared.owner == "original" && NotificationCenter.default.snapshots.isEmpty, "rejected import cannot write or notify")
''')
        swift = swift.replace("OVERLAP_ASSERTION", r'''
        expect(snapshot.pronunciationProfiles == [snapshot.settings.owner], "admitted export remains a consistent snapshot")
        try await service.restore(document("B"))
        let freshExport = try await service.makeBackupDocument()
        expect(freshExport.pronunciationProfiles == ["B"] && freshExport.settings.owner == "B", "import and export can retry after owner finishes")
''')
        swift = swift.replace("CURRENT_TESTS", r'''
        // Reject complete imports before any profile/settings mutation when
        // existing capture, processing, preparation, download or cleanup owns the app.
        for blocker in 0..<19 {
            await reset()
            let asr = AppServices.shared.asr
            switch blocker {
            case 0: _ = try asr.acquireExclusiveActivity(.dictation)
            case 1: _ = try asr.acquireExclusiveActivity(.fileTranscription)
            case 2: _ = try asr.acquireExclusiveActivity(.localAPI)
            case 3: _ = try asr.acquireExclusiveActivity(.modelMaintenance)
            case 4: asr.isRunning = true
            case 5: asr.isStarting = true
            case 6: asr.isStoppingFinalTranscription = true
            case 7: asr.recordingBufferHandoffGate.isRecovering = true
            case 8: asr.isMicrophonePreviewRequested = true
            case 9: asr.isMicrophonePreviewActive = true
            case 10: asr.hasActiveModelDownload = true
            case 11: asr.hasActiveModelPreparation = true
            case 12: asr.deletingModelID = "fixture"
            case 13: asr.providerResetDrain = UUID()
            case 14: asr.isCancellingModelPreparation = true
            case 15: asr.isAsrReady = false; asr.isLoadingModel = true
            case 16: asr.isCancellingModelDownload = true
            case 17: asr.isTerminating = true
            default: asr.isAsrReady = false; asr.isDownloadingModel = true
            }
            let originalLease = asr.activeActivityLease
            do {
                try await service.restore(document("busy"))
                fatalError("Active work must reject the import before any writes")
            } catch ASRActivityError.settingsRestoreUnavailable {
                expect(ASRActivityError.settingsRestoreUnavailable.localizedDescription.contains("import the backup again"), "busy rejection gives an explicit retry")
            }
            let untouched = await PronunciationDictionaryStore.shared.state()
            expect(untouched.2 == 0 && untouched.0 == ["original"], "busy import must not replace profiles")
            expect(SettingsStore.shared.owner == "original", "busy import must preserve settings")
            expect(NotificationCenter.default.snapshots.isEmpty && asr.activeActivityLease == originalLease, "busy import must not notify or release another activity")
            // No queued automatic import: a fresh explicit retry is required.
            AppServices.shared.asr = ASRService()
            try await service.restore(document("retry"))
            expect(SettingsStore.shared.owner == "retry" && AppServices.shared.asr.activeActivityLease == nil, "busy rejection releases backup gate for explicit retry")
        }

        // Reverse overlap: an admitted import has not yet replaced profiles.
        let restoreGate = Gate()
        await reset(restoreGate: restoreGate)
        let firstRestore = Task { try await service.restore(document("A")) }
        await awaitGate(restoreGate)
        let restoringASR = AppServices.shared.asr
        expect(restoringASR.activeExclusiveActivity == .settingsRestore, "import reserves ASR before the profile actor hop")
        for activity: ASRExclusiveActivity in [.dictation, .fileTranscription, .localAPI, .modelMaintenance] {
            do {
                _ = try restoringASR.acquireExclusiveActivity(activity)
                fatalError("A new activity must not race into the suspended import")
            } catch ASRActivityError.activityInProgress(let existing) {
                expect(existing == .settingsRestore, "competing activity sees the exact import owner")
            }
        }
        await busy { _ = try await service.makeBackupDocument() }
        await busy { try await service.restore(document("B")) }
        let beforeReplace = await PronunciationDictionaryStore.shared.state()
        expect(beforeReplace.2 == 1 && beforeReplace.1 == 0, "reverse overlap is rejected before export snapshot or second profile write")
        await restoreGate.release(); try await firstRestore.value
        expect(restoringASR.activeActivityLease == nil && restoringASR.admissions == 1 && restoringASR.releases == 1, "successful import releases its exact ASR reservation once")
        let nextDictation = try restoringASR.acquireExclusiveActivity(.dictation)
        restoringASR.releaseExclusiveActivity(nextDictation)
        let afterRestore = try await service.makeBackupDocument()
        expect(afterRestore.settings.owner == "A" && afterRestore.pronunciationProfiles == ["A"], "admitted restore publishes one complete document")

        // Restore has no await after the UI notification. Observe synchronous
        // reset arming, then queue capture admission before restore returns;
        // it must never observe the old ready-model state.
        await reset()
        let unchangedASR = AppServices.shared.asr
        var queuedCapture: Task<Void, Never>?
        NotificationCenter.default.onPost = {
            expect(unchangedASR.activeExclusiveActivity == .settingsRestore && unchangedASR.providerResetPending, "UI observers run after model retirement is armed while import admission is held")
            queuedCapture = Task { @MainActor in
                expect(!unchangedASR.isAsrReady && unchangedASR.completedResets == 1, "queued capture sees retired ready-model state before admission")
                do {
                    let lease = try unchangedASR.acquireExclusiveActivity(.dictation)
                    unchangedASR.releaseExclusiveActivity(lease)
                } catch { fatalError("Capture should be retryable after the completed fixture reset") }
            }
        }
        try await service.restore(document("unchanged"))
        await queuedCapture?.value
        expect(NotificationCenter.default.snapshots == ["unchanged"], "synchronous observers see the restored settings")
        expect(unchangedASR.recoveryRequests == 1 && unchangedASR.completedResets == 1, "import arms exactly one reset/recovery")
        expect(!unchangedASR.providerResetPending && unchangedASR.activeActivityLease == nil, "queued capture leaves no stale reset or import reservation")

        // Cancel a read-only export while actor reply is delayed: no document or write.
        let cancelledGate = Gate()
        await reset(exportGate: cancelledGate)
        let cancelledExport = Task { try await service.makeBackupDocument() }
        await awaitGate(cancelledGate); cancelledExport.cancel(); await cancelledGate.release()
        do { _ = try await cancelledExport.value; fatalError("Expected cancellation") } catch is CancellationError {}
        expect(SettingsStore.shared.owner == "original" && NotificationCenter.default.snapshots.isEmpty, "cancelled export has no writes/notifications")
        _ = try await service.makeBackupDocument()
        try await service.restore(document("after-export-cancel"))
        expect(SettingsStore.shared.owner == "after-export-cancel", "cancelled export releases gate for both operations")

        // A profile write admitted before cancellation must finish the matching
        // synchronous commit rather than leave new profiles with old settings.
        let cancelledRestoreGate = Gate()
        await reset(restoreGate: cancelledRestoreGate)
        let cancelledRestore = Task { try await service.restore(document("cancelled")) }
        await awaitGate(cancelledRestoreGate); cancelledRestore.cancel(); await cancelledRestoreGate.release()
        try await cancelledRestore.value
        expect(AppServices.shared.asr.activeActivityLease == nil && AppServices.shared.asr.releases == 1, "cancelled admitted import releases its ASR reservation")
        let completed = try await service.makeBackupDocument()
        expect(completed.pronunciationProfiles == ["cancelled"] && completed.settings.owner == "cancelled", "cancellation after profile admission finishes a consistent restore")
        expect(NotificationCenter.default.snapshots.count == 1, "completed cancelled restore notifies exactly once")

        // Cancellation before admission prevents all dependency work and releases gate.
        for isRestore in [false, true] {
            await reset()
            let task = Task { () throws -> Void in
                withUnsafeCurrentTask { $0?.cancel() }
                if isRestore { try await service.restore(document("unstarted")) }
                else { _ = try await service.makeBackupDocument() }
            }
            do { try await task.value; fatalError("Expected early cancellation") } catch is CancellationError {}
            let untouched = await PronunciationDictionaryStore.shared.state()
            expect(untouched.1 == 0 && untouched.2 == 0, "pre-cancelled operation never touches dependencies")
            _ = try await service.makeBackupDocument()
            try await service.restore(document("retry"))
            expect(SettingsStore.shared.owner == "retry", "early cancellation clears admission flag")
        }
        // Every failure path releases its hold and preserves non-effects.
        await reset()
        await PronunciationDictionaryStore.shared.setup(reject: true)
        do { try await service.restore(document("failed")); fatalError("Expected store failure") } catch ProbeFailure.storage {}
        expect(SettingsStore.shared.owner == "original" && NotificationCenter.default.snapshots.isEmpty, "profile failure has no settings/notification effects")
        expect(AppServices.shared.asr.activeActivityLease == nil && AppServices.shared.asr.releases == 1, "profile failure releases the exact ASR reservation")
        await PronunciationDictionaryStore.shared.setup()
        _ = try await service.makeBackupDocument()
        try await service.restore(document("retry"))
        expect(SettingsStore.shared.owner == "retry", "profile failure clears gate")
        await reset()
        var invalid = document("invalid"); invalid.schemaVersion = .init(major: 99, minor: 0)
        do { try await service.restore(invalid); fatalError("Expected schema failure") } catch BackupServiceError.unsupportedSchemaVersion {}
        let rejected = await PronunciationDictionaryStore.shared.state()
        expect(rejected.2 == 0 && SettingsStore.shared.owner == "original", "schema validation rejects before profile write")
        _ = try await service.makeBackupDocument()
        let afterSchemaFailure = await PronunciationDictionaryStore.shared.state()
        expect(afterSchemaFailure.1 == 1, "schema failure clears gate")

        await reset()
        var legacy = document("legacy"); legacy.pronunciationProfiles = nil
        try await service.restore(legacy)
        let legacyExport = try await service.makeBackupDocument()
        expect(legacyExport.pronunciationProfiles == [] && legacyExport.settings.owner == "legacy", "legacy import clears newer pronunciation profiles")
        expect(SettingsStore.shared.dictationLanguage == "en", "absent additive settings remain unchanged")
        var modern = document("modern")
        modern.settings.dictationLanguage = "fr"
        try await service.restore(modern)
        expect(SettingsStore.shared.dictationLanguage == "fr", "present additive settings are restored")

        // Deliberately document the limit: ordinary dictionary/settings edits do
        // not participate in BackupService admission. This gate cannot serialize them.
        let manualGate = Gate()
        await reset(exportGate: manualGate)
        let manualExport = Task { try await service.makeBackupDocument() }
        await awaitGate(manualGate)
        await PronunciationDictionaryStore.shared.ordinaryEdit(["manual"])
        SettingsStore.shared.owner = "manual"
        await manualGate.release()
        let manualSnapshot = try await manualExport.value
        expect(manualSnapshot.pronunciationProfiles == ["original"] && manualSnapshot.settings.owner == "manual", "service gate does not falsely serialize ordinary dictionary/settings mutations")
        expect(AppServices.shared.asr.activeActivityLease == nil, "no completed test leaves import admission held")
        print("LIMIT: ordinary dictionary/settings edits remain outside backup-operation admission")
        print("PASS: \(assertions) production-method concurrency assertions")
''')
    with tempfile.TemporaryDirectory(prefix="rogerthat-backup-concurrency-") as directory:
        swift_path = Path(directory) / "Probe.swift"
        binary = Path(directory) / "probe"
        swift_path.write_text(swift)
        subprocess.run(["xcrun", "swiftc", "-parse-as-library", str(swift_path), "-o", str(binary)],
                       cwd=repo, env=environment, check=True, timeout=60)
        subprocess.run([str(binary)], env=environment, check=True, timeout=20)


if __name__ == "__main__":
    main()
