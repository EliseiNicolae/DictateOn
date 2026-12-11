@testable import Roger_That_Debug
import Foundation
import XCTest

@MainActor
final class PronunciationModelRevisionTests: XCTestCase {
    private static let removedModelKey = "fluid-parakeet-mini:sha256:" + String(repeating: "a", count: 64)

    func testFamilySelectionPrefersExactEligibleProfileAndPreservesStorage() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("profiles.json")
        let store = PronunciationDictionaryStore(fileURL: url)
        let id = UUID()
        let target = ParakeetSpeechModelCatalog.v3.pronunciationModelKey
        let source = Self.profile(entryID: id, key: ParakeetSpeechModelCatalog.v2.pronunciationModelKey)
        try await store.upsert(dictionaryEntryID: id, label: source.label, modelKey: source.modelKey, enrollments: source.enrollments)
        let before = try Data(contentsOf: url)
        let shared = await store.sharedProfiles(modelKey: target, hiddenSize: source.hiddenSize)
        XCTAssertEqual(shared.map(\.modelKey), [source.modelKey])
        XCTAssertEqual(shared.first?.enrollments, source.enrollments)
        XCTAssertEqual(try Data(contentsOf: url), before, "Family reads never relabel or rewrite enrollment data")
        let incompatible = await store.sharedProfiles(modelKey: target, hiddenSize: source.hiddenSize + 1)
        XCTAssertTrue(incompatible.isEmpty)
        let unrelated = await store.sharedProfiles(modelKey: "whisper", hiddenSize: source.hiddenSize)
        XCTAssertTrue(unrelated.isEmpty)
        let exact = Self.profile(entryID: id, key: target)
        var incomplete = exact
        incomplete.enrollments = Array(exact.enrollments.prefix(1))
        XCTAssertEqual(PronunciationDictionaryStore.selectSharedProfiles([source, incomplete], modelKey: target, hiddenSize: 2), [source])
        for ordered in [[source, exact], [exact, source]] {
            XCTAssertEqual(PronunciationDictionaryStore.selectSharedProfiles(ordered, modelKey: target, hiddenSize: 2), [exact])
        }
        let keys = ParakeetSpeechModelCatalog.descriptors.map(\.pronunciationModelKey)
        for sourceKey in keys {
            for targetKey in keys {
                XCTAssertTrue(ParakeetSpeechModelCatalog.sharesPronunciationFamily(sourceKey, with: targetKey))
            }
        }
        for invalid in ["", "whisper", "parakeet-v4", Self.removedModelKey] {
            XCTAssertFalse(ParakeetSpeechModelCatalog.sharesPronunciationFamily(invalid, with: target))
        }
    }

    func testRecordingsFromRemovedModelsStaySavedButAreNeverMatched() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("profiles.json")
        let store = PronunciationDictionaryStore(fileURL: url)
        let removed = Self.profile(entryID: UUID(), key: Self.removedModelKey)
        try await store.upsert(dictionaryEntryID: removed.dictionaryEntryID, label: removed.label, modelKey: removed.modelKey, enrollments: removed.enrollments)
        let before = try Data(contentsOf: url)
        let shared = await store.sharedProfiles(modelKey: ParakeetSpeechModelCatalog.v3.pronunciationModelKey, hiddenSize: removed.hiddenSize)
        XCTAssertTrue(shared.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), before)
        let all = await store.allProfiles()
        XCTAssertEqual(all.map(\.modelKey), [Self.removedModelKey])
        XCTAssertThrowsError(try DictionaryMatchPlayground.targetProfile(from: [removed], target: removed.label)) { error in
            XCTAssertTrue(error is DictionaryMatchPlaygroundError)
        }
        let current = Self.profile(entryID: UUID(), key: ParakeetSpeechModelCatalog.v3.pronunciationModelKey)
        XCTAssertEqual(try DictionaryMatchPlayground.targetProfile(from: [removed, current], target: current.label), current)
        #if arch(arm64)
        XCTAssertTrue(DictionaryPronunciationReferences.make(profiles: [removed]).isEmpty)
        XCTAssertTrue(DictionaryPronunciationReferences.make(profiles: [removed], compatibleModelKey: "parakeet-v3").isEmpty)
        for key in ["parakeet-v2", "parakeet-v3"] {
            XCTAssertEqual(DictionaryPronunciationReferences.make(profiles: [Self.profile(entryID: UUID(), key: key)]).count, 3)
        }
        let v2 = Self.profile(entryID: UUID(), key: "parakeet-v2")
        XCTAssertEqual(DictionaryPronunciationReferences.make(profiles: [removed, v2], compatibleModelKey: "parakeet-v3").count, 3)
        #endif
    }

    func testNegativeFramesStayWithTheirOwnModel() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("negative.plist")
        let store = DictionaryNegativeExampleStore(url: url, collectionEnabled: { true })
        let frames = DictionaryMatchFrames(hiddenSize: 2, values: [1, 0, 1, 0])
        let revision = await store.revision()
        for key in ["parakeet-v2", "parakeet-v3"] {
            let id = UUID()
            let evidence = DictionaryAcousticEvidence(id: UUID(), entryID: id, label: "Current", profileKey: "fixture", modelKey: key, sourceWordRange: 0..<1, frames: frames)
            try await store.save(.init(evidence: evidence, correctedText: "different", expiresAt: Date().addingTimeInterval(60)), expectedRevision: revision)
            let own = await store.frames(entryID: id, profileKey: "fixture", modelKey: key)
            XCTAssertEqual(own, [frames])
            let other = await store.frames(entryID: id, profileKey: "fixture", modelKey: key == "parakeet-v2" ? "parakeet-v3" : "parakeet-v2")
            XCTAssertTrue(other.isEmpty)
        }
        let saved = try PropertyListDecoder().decode([DictionaryNegativeExampleStore.Example].self, from: Data(contentsOf: url))
        XCTAssertEqual(Set(saved.map(\.modelKey)), ["parakeet-v2", "parakeet-v3"])
    }

    #if arch(arm64)
    func testProfileCannotMixEnrollmentVectorsFromDifferentModels() {
        var profile = Self.profile(entryID: UUID(), key: "parakeet-v3")
        profile.enrollments[0] = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 6, modelKey: "parakeet-v2")
        XCTAssertTrue(DictionaryPronunciationReferences.make(profiles: [profile]).isEmpty)
    }

    func testRemovedModelAudioEvidenceIsRejectedBeforeAnyModelLoad() async throws {
        let evidence = DictionaryLearningAudioEvidence(
            recordingID: UUID(),
            modelKey: Self.removedModelKey,
            observedText: "fluid boys",
            sourceWordRange: 0..<1,
            sourceSampleRange: 0..<1,
            focalSampleRange: 0..<1,
            samples: [0.1]
        )
        do {
            _ = try await OriginalAudioEmbeddingExtractor.extract(evidence)
            XCTFail("Evidence from a removed model must never load an encoder")
        } catch let error as PronunciationDictionaryStoreError {
            XCTAssertEqual(error, .inconsistentEnrollment)
        }
    }
    #endif

    private static func profile(entryID: UUID, key: String) -> PronunciationDictionaryProfile {
        let captures = Array(repeating: PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 6, modelKey: key), count: 3)
        return PronunciationDictionaryProfile(dictionaryEntryID: entryID, label: "FluidVoice", modelKey: key, hiddenSize: 2, enrollments: captures)
    }
}
