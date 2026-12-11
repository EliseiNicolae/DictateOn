@testable import Roger_That_Debug
import Foundation
import XCTest
import ZeppelinEmbed

/// The sidebar search index.
///
/// `reconcile` is the only write path, so these tests pin the one property it must
/// have: after any call, the namespace equals the records handed in, whatever was
/// there before.
final class SearchIndexTests: XCTestCase {
    private var root: URL!
    private var index: SearchIndex!

    override func setUpWithError() throws {
        self.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SearchIndexTests-\(UUID().uuidString)", isDirectory: true)
        self.index = SearchIndex(root: FluidZeppelinRoot(root: self.root))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.root)
        self.root = nil
        self.index = nil
    }

    private static func record(_ text: String, revision: UInt64 = 1) -> SearchIndexRecord {
        SearchIndexRecord(id: UUID(), revision: revision, timestamp: Date(), text: text)
    }

    private func ids(_ kind: SearchIndexKind, query: String) async throws -> Set<UUID> {
        try Set(await self.index.query(kind, text: query, limit: 50).map(\.id))
    }

    private func count(_ kind: SearchIndexKind) async throws -> Int {
        try Int(await self.index.namespace(kind).count().count)
    }

    // MARK: - Reconcile

    func testFirstReconcileIndexesEveryRowAndTheSecondWritesNothing() async throws {
        let records = (1...3).map { Self.record("meeting number \($0)") }

        let first = try await self.index.reconcile(.transcripts, with: records)
        XCTAssertEqual(first, .init(upserted: 3, deleted: 0))
        let count = try await self.count(.transcripts)
        XCTAssertEqual(count, 3)

        let second = try await self.index.reconcile(.transcripts, with: records)
        XCTAssertEqual(second, .init(upserted: 0, deleted: 0))
    }

    /// Covers delete, clear, and the silent evictions at the transcript cap:
    /// the index only ever sees "these are the rows now".
    func testRowsMissingFromTheStoreAreDeleted() async throws {
        let records = (1...4).map { Self.record("harbour lights \($0)") }
        try await self.index.reconcile(.transcripts, with: records)

        let kept = Array(records.prefix(2))
        let report = try await self.index.reconcile(.transcripts, with: kept)
        XCTAssertEqual(report, .init(upserted: 0, deleted: 2))
        let found = try await self.ids(.transcripts, query: "harbour")
        XCTAssertEqual(found, Set(kept.map(\.id)))

        let cleared = try await self.index.reconcile(.transcripts, with: [])
        XCTAssertEqual(cleared, .init(upserted: 0, deleted: 2))
        let count = try await self.count(.transcripts)
        XCTAssertEqual(count, 0)
    }

    func testAHigherRevisionReplacesTheTextAndAnEqualOneIsLeftAlone() async throws {
        let original = Self.record("first draft", revision: 10)
        try await self.index.reconcile(.transcripts, with: [original])

        let same = try await self.index.reconcile(.transcripts, with: [original])
        XCTAssertEqual(same.upserted, 0)

        let edited = SearchIndexRecord(
            id: original.id, revision: 11, timestamp: original.timestamp, text: "second draft"
        )
        let report = try await self.index.reconcile(.transcripts, with: [edited])
        XCTAssertEqual(report.upserted, 1)
        let old = try await self.ids(.transcripts, query: "first")
        XCTAssertTrue(old.isEmpty)
        let new = try await self.ids(.transcripts, query: "second")
        XCTAssertEqual(new, [original.id])
    }

    func testLowerAndEqualRevisionsCannotReplaceNewerIndexedText() async throws {
        let latest = Self.record("latest harbour manuscript", revision: 9)
        try await self.index.reconcile(.transcripts, with: [latest])
        for revision: UInt64 in [1, 9] {
            let stale = SearchIndexRecord(id: latest.id, revision: revision, timestamp: latest.timestamp, text: "obsolete lighthouse manuscript")
            let report = try await self.index.reconcile(.transcripts, with: [stale])
            XCTAssertEqual(report, .init(upserted: 0, deleted: 0))
            let current = try await self.ids(.transcripts, query: "harb")
            let replaced = try await self.ids(.transcripts, query: "lighth")
            XCTAssertEqual(current, [latest.id])
            XCTAssertTrue(replaced.isEmpty)
        }
    }

    func testSealedRecordOnlyNamespaceReopensWithoutBackfillAndKeepsPrefixMatches() async throws {
        XCTAssertNil(SearchIndex.spec.vectorSpace)
        XCTAssertTrue(SearchIndex.spec.attributes.isEmpty)
        let directory = self.root.appendingPathComponent("sealed", isDirectory: true)
        let records = [Self.record("meeting notes from monday"), Self.record("harbour lights at dusk")]
        let initialRoot = FluidZeppelinRoot(root: directory)
        let initial = SearchIndex(root: initialRoot)
        do {
            try await initial.reconcile(.transcripts, with: records)
            let store = try await initial.namespace(.transcripts)
            _ = try await store.seal()
            let sealed = try await store.stats()
            XCTAssertEqual(sealed.activeRowCount, 0, "Record-only rows must leave the active segment when sealed")
        } catch {
            await initialRoot.closeAll()
            throw error
        }
        await initialRoot.closeAll()

        // Distinct roots and actor handles exercise the actual reopen path, not
        // the cached namespace task from the first reconcile.
        for _ in 0..<3 {
            let reopenedRoot = FluidZeppelinRoot(root: directory)
            let reopened = SearchIndex(root: reopenedRoot)
            do {
                let report = try await reopened.reconcile(.transcripts, with: records)
                XCTAssertEqual(report, .init(upserted: 0, deleted: 0))
                for typed in ["mee", "meetin", "notes mo"] {
                    let hits = try await reopened.query(.transcripts, text: typed, limit: 10)
                    XCTAssertEqual(Set(hits.map(\.id)), [records[0].id])
                }
                let store = try await reopened.namespace(.transcripts)
                let sealed = try await store.stats()
                XCTAssertEqual(sealed.activeRowCount, 0, "An unchanged reopen must not create a fresh active backfill")
            } catch {
                await reopenedRoot.closeAll()
                throw error
            }
            await reopenedRoot.closeAll()
        }
    }

    func testReopenedIndexAppliesInsertDeleteAndRestoredRevisionWithoutRevivingOldText() async throws {
        let directory = self.root.appendingPathComponent("revisions", isDirectory: true)
        let kept = Self.record("original harbour text", revision: 6)
        let removed = Self.record("removed lighthouse text", revision: 4)
        let initialRoot = FluidZeppelinRoot(root: directory)
        let initial = SearchIndex(root: initialRoot)
        do {
            try await initial.reconcile(.transcripts, with: [kept, removed])
            let store = try await initial.namespace(.transcripts)
            _ = try await store.seal()
        } catch {
            await initialRoot.closeAll()
            throw error
        }
        await initialRoot.closeAll()

        let reopenedRoot = FluidZeppelinRoot(root: directory)
        let reopened = SearchIndex(root: reopenedRoot)
        do {
            let restored = SearchIndexRecord(id: kept.id, revision: 7, timestamp: kept.timestamp, text: "restored mountain text")
            let inserted = Self.record("new river text")
            let report = try await reopened.reconcile(.transcripts, with: [restored, inserted])
            XCTAssertEqual(report, .init(upserted: 2, deleted: 1))
            let restoredHits = try await reopened.query(.transcripts, text: "mount", limit: 10)
            let insertedHits = try await reopened.query(.transcripts, text: "riv", limit: 10)
            let oldHits = try await reopened.query(.transcripts, text: "harbour", limit: 10)
            let deletedHits = try await reopened.query(.transcripts, text: "lighthouse", limit: 10)
            XCTAssertEqual(Set(restoredHits.map(\.id)), [kept.id])
            XCTAssertEqual(Set(insertedHits.map(\.id)), [inserted.id])
            XCTAssertTrue(oldHits.isEmpty)
            XCTAssertTrue(deletedHits.isEmpty)
        } catch {
            await reopenedRoot.closeAll()
            throw error
        }
        await reopenedRoot.closeAll()
    }

    func testUnchangedLegacyBackfillSealsOnceAndSmallSubsequentWritesStayActive() async throws {
        let directory = self.root.appendingPathComponent("maintenance", isDirectory: true)
        let records = (0..<260).map { Self.record("maintenance harbour entry \($0)") }
        let legacyRoot = FluidZeppelinRoot(root: directory)
        let legacy = SearchIndex(root: legacyRoot, maintenanceActiveRowLimit: nil)
        do {
            try await legacy.reconcile(.transcripts, with: records)
            let store = try await legacy.namespace(.transcripts)
            let stats = try await store.stats()
            XCTAssertEqual(stats.activeRowCount, 260)
        } catch {
            await legacyRoot.closeAll()
            throw error
        }
        await legacyRoot.closeAll()

        let maintainedRoot = FluidZeppelinRoot(root: directory)
        let maintained = SearchIndex(root: maintainedRoot)
        do {
            let backfill = try await maintained.reconcile(.transcripts, with: records)
            XCTAssertEqual(backfill, .init(upserted: 0, deleted: 0), "Sealing must not relabel unchanged records as new writes")
            let store = try await maintained.namespace(.transcripts)
            let first = try await store.stats()
            XCTAssertEqual(first.activeRowCount, 0)
            XCTAssertGreaterThan(first.segmentBytes, 0)
            let repeated = try await maintained.reconcile(.transcripts, with: records)
            let second = try await store.stats()
            XCTAssertEqual(repeated, .init(upserted: 0, deleted: 0))
            XCTAssertEqual(second.segmentBytes, first.segmentBytes, "An unchanged snapshot must not create another segment")
            XCTAssertEqual(second.activeRowCount, 0)

            let added = Self.record("one additional river entry")
            let insertion = try await maintained.reconcile(.transcripts, with: records + [added])
            let smallWrite = try await store.stats()
            XCTAssertEqual(insertion, .init(upserted: 1, deleted: 0))
            XCTAssertEqual(smallWrite.activeRowCount, 1, "Do not seal after every dictation")
            let hits = try await maintained.query(.transcripts, text: "additional riv", limit: 10)
            XCTAssertEqual(Set(hits.map(\.id)), [added.id])
        } catch {
            await maintainedRoot.closeAll()
            throw error
        }
        await maintainedRoot.closeAll()
    }

    func testFailedSealingPreservesSearchableRecordsAndRetriesOnNextSnapshot() async throws {
        let directory = self.root.appendingPathComponent("maintenance-failure", isDirectory: true)
        let namespace = directory.appendingPathComponent(SearchIndexKind.transcripts.rawValue, isDirectory: true)
        let database = FluidZeppelinRoot(root: directory)
        let records = (0..<260).map { Self.record("permission harbour entry \($0)") }
        let legacy = SearchIndex(root: database, maintenanceActiveRowLimit: nil)
        do {
            try await legacy.reconcile(.transcripts, with: records)
            // The live WAL handle stays writable; immutable segment publication
            // needs a new directory entry and must fail under these permissions.
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: namespace.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: namespace.path) }
            let permissionProbe = namespace.appendingPathComponent("permission-probe")
            var deniesCreation = false
            do {
                try Data([0]).write(to: permissionProbe, options: .withoutOverwriting)
            } catch {
                deniesCreation = true
            }
            if !deniesCreation {
                try? FileManager.default.removeItem(at: permissionProbe)
                throw XCTSkip("The test runner can create files despite private directory permissions")
            }
            let maintained = SearchIndex(root: database)
            let report = try await maintained.reconcile(.transcripts, with: records)
            XCTAssertEqual(report, .init(upserted: 0, deleted: 0), "Maintenance failure must not fail an otherwise successful reconcile")
            let store = try await maintained.namespace(.transcripts)
            let failedStats = try await store.stats()
            XCTAssertEqual(failedStats.activeRowCount, 260)
            let hits = try await maintained.query(.transcripts, text: "permission harb", limit: 300)
            XCTAssertEqual(Set(hits.map(\.id)), Set(records.map(\.id)))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: namespace.path)
            let retry = try await maintained.reconcile(.transcripts, with: records)
            let retriedStats = try await store.stats()
            XCTAssertEqual(retry, .init(upserted: 0, deleted: 0))
            XCTAssertEqual(retriedStats.activeRowCount, 0)
            let restoredHits = try await maintained.query(.transcripts, text: "permission harb", limit: 300)
            XCTAssertEqual(Set(restoredHits.map(\.id)), Set(records.map(\.id)))
        } catch {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: namespace.path)
            await database.closeAll()
            throw error
        }
        await database.closeAll()
    }

    /// A damaged namespace is moved aside by `FluidZeppelinRoot`; the next reconcile
    /// then refills the empty one. Nothing is lost because the store still has it.
    func testAResetNamespaceIsRefilledByTheNextReconcile() async throws {
        let records = (1...3).map { Self.record("recoverable \($0)") }
        try await self.index.reconcile(.transcripts, with: records)
        try await self.index.namespace(.transcripts).close()

        let manifest = self.root
            .appendingPathComponent(SearchIndexKind.transcripts.rawValue, isDirectory: true)
            .appendingPathComponent("manifest.ze")
        let original = try Data(contentsOf: manifest)
        try original.prefix(original.count / 2).write(to: manifest)

        // A fresh root, as after a relaunch: the cached handle above is gone.
        self.index = SearchIndex(root: FluidZeppelinRoot(root: self.root))
        let report = try await self.index.reconcile(.transcripts, with: records)
        XCTAssertEqual(report, .init(upserted: 3, deleted: 0))
        let found = try await self.ids(.transcripts, query: "recoverable")
        XCTAssertEqual(found, Set(records.map(\.id)))
    }

    // MARK: - Query

    /// The reason for zeppelin-embed 0.3.0: the last word is a prefix, and thanks to
    /// its two-way expansion the mid-word states of a stemmed word still match.
    func testTheLastWordMatchesAsAPrefixWhileTyping() async throws {
        let meeting = Self.record("meeting notes from monday")
        let other = Self.record("the harbour lights at dusk")
        try await self.index.reconcile(.transcripts, with: [meeting, other])

        for typed in ["mee", "meet", "meeti", "meetin", "meeting", "notes mo"] {
            let found = try await self.ids(.transcripts, query: typed)
            XCTAssertEqual(found, [meeting.id], "\"\(typed)\" should find the meeting entry")
        }
        let blank = try await self.index.query(.transcripts, text: "   ", limit: 10)
        XCTAssertTrue(blank.isEmpty)
    }

    // MARK: - Records

    /// `text` is already the speaker segments joined, so they must not be indexed
    /// again on top of it.
    func testTranscriptRecordDoesNotDuplicateSpeakerSegments() {
        let entry = FileTranscriptionEntry(
            fileName: "standup.m4a",
            duration: 1,
            processingTime: 1,
            confidence: 1,
            text: "[00:00] Alice: hello there\n\n[00:05] Bob: hello back",
            speakerSegments: [
                SpeakerTranscriptSegment(speaker: "Alice", startSeconds: 0, endSeconds: 5, text: "hello there"),
                SpeakerTranscriptSegment(speaker: "Bob", startSeconds: 5, endSeconds: 9, text: "hello back"),
            ]
        )
        let text = entry.searchRecord.text
        XCTAssertEqual(text.components(separatedBy: "hello").count - 1, 2)
        XCTAssertTrue(text.hasPrefix("standup.m4a\n"))
    }
}

private actor SearchReconcileProbe {
    struct Call: Sendable {
        let kind: SearchIndexKind
        let records: [SearchIndexRecord]
    }

    enum Failure: Error { case unavailable }

    private var recorded: [Call] = []
    private var gates: [Int: CheckedContinuation<Void, Never>] = [:]
    private var released = false
    private var active: [SearchIndexKind: Int] = [:]
    private var peak: [SearchIndexKind: Int] = [:]
    private let gatedCallCount: Int
    private let failingCalls: Set<Int>

    init(gatedCallCount: Int = 2, failingCalls: Set<Int> = []) {
        self.gatedCallCount = gatedCallCount
        self.failingCalls = failingCalls
    }

    func reconcile(_ kind: SearchIndexKind, records: [SearchIndexRecord]) async throws -> SearchIndex.ReconcileReport {
        let number = self.recorded.count
        self.recorded.append(Call(kind: kind, records: records))
        self.active[kind, default: 0] += 1
        self.peak[kind] = max(self.peak[kind, default: 0], self.active[kind, default: 0])
        defer { self.active[kind, default: 0] -= 1 }
        if !self.released, number < self.gatedCallCount {
            await withCheckedContinuation { self.gates[number] = $0 }
        }
        if self.failingCalls.contains(number) { throw Failure.unavailable }
        return .init(upserted: records.count, deleted: 0)
    }

    func calls() -> [Call] { self.recorded }
    func maximumConcurrentCalls(_ kind: SearchIndexKind) -> Int { self.peak[kind, default: 0] }
    func release(_ number: Int) { self.gates.removeValue(forKey: number)?.resume() }

    func releaseAll() {
        self.released = true
        let gates = self.gates.values
        self.gates.removeAll()
        for gate in gates {
            gate.resume()
        }
    }
}

@MainActor
final class SearchIndexCoordinatorSchedulingTests: XCTestCase {
    private func entry(_ text: String) -> FileTranscriptionEntry {
        FileTranscriptionEntry(fileName: "fixture.m4a", duration: 1, processingTime: 1, confidence: 1, text: text)
    }

    private func withProbe(failingCalls: Set<Int> = [], preparationTimeout: Duration = .seconds(20), _ body: (SearchIndexCoordinator, SearchReconcileProbe, () -> Int) async throws -> Void) async throws {
        let probe = SearchReconcileProbe(failingCalls: failingCalls)
        var refreshCount = 0
        let coordinator = SearchIndexCoordinator(
            reconcile: { kind, records in
                try await probe.reconcile(kind, records: records)
            },
            refresh: { refreshCount += 1 },
            preparationTimeout: preparationTimeout
        )
        do {
            try await body(coordinator, probe) { refreshCount }
        } catch {
            await probe.releaseAll()
            await coordinator.stop()
            throw error
        }
        await probe.releaseAll()
        await coordinator.stop()
    }

    private func waitForCalls(_ count: Int, in probe: SearchReconcileProbe) async throws {
        try await self.waitUntil { await probe.calls().count >= count }
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await condition() else {
            XCTFail("A bounded search scheduling condition did not complete")
            throw SearchReconcileProbe.Failure.unavailable
        }
    }

    func testRapidSnapshotsKeepOneWorkerAndOnlyTheLatestSuccessor() async throws {
        try await self.withProbe { coordinator, probe, refreshCount in
            let first = self.entry("first snapshot")
            coordinator.submit(.transcripts([first]))
            coordinator.flush()
            try await self.waitForCalls(1, in: probe)
            var latest = first
            for number in 0..<100 {
                latest = self.entry("latest snapshot \(number)")
                coordinator.submit(.transcripts([latest]))
                coordinator.flush()
            }
            let before = await probe.calls()
            XCTAssertEqual(before.count, 1, "A blocked reconcile must not spawn a task chain")
            var completed = false
            var captureStarted = false
            let barrier = Task { captureStarted = true; try await coordinator.waitUntilCurrent(); completed = true }
            try await self.waitUntil { captureStarted }
            await probe.release(0)
            try await self.waitForCalls(2, in: probe)
            XCTAssertFalse(completed, "The current snapshot barrier must include the captured latest snapshot")
            XCTAssertEqual(refreshCount(), 0, "Do not refresh results from an intermediate snapshot")
            let calls = await probe.calls()
            XCTAssertEqual(calls.map { $0.records.map(\.id) }, [[first.id], [latest.id]])
            XCTAssertEqual(calls[1].records.first?.text, latest.searchRecord.text)
            await probe.release(1)
            try await self.waitUntil { completed }
            try await barrier.value
            try await self.waitUntil { refreshCount() == 1 }
            let peak = await probe.maximumConcurrentCalls(.transcripts)
            XCTAssertEqual(peak, 1)
        }
    }

    func testCapturedBarrierIsNotExtendedByLaterSnapshots() async throws {
        try await self.withProbe { coordinator, probe, _ in
            coordinator.submit(.transcripts([self.entry("captured snapshot")]))
            coordinator.flush()
            try await self.waitForCalls(1, in: probe)
            var completed = false
            var captureStarted = false
            let barrier = Task { captureStarted = true; try await coordinator.waitUntilCurrent(); completed = true }
            // Let the barrier capture generation one before sending generation two.
            try await self.waitUntil { captureStarted }
            coordinator.submit(.transcripts([self.entry("later snapshot")]))
            await probe.release(0)
            try await self.waitForCalls(2, in: probe)
            try await self.waitUntil { completed }
            try await barrier.value
            await probe.release(1)
            try await coordinator.waitUntilCurrent()
        }
    }

    func testStopDropsQueuedSnapshotsCancelsWaitersAndDrainsCurrentWork() async throws {
        try await self.withProbe { coordinator, probe, refreshCount in
            coordinator.submit(.transcripts([self.entry("running snapshot")]))
            coordinator.flush()
            try await self.waitForCalls(1, in: probe)
            coordinator.submit(.transcripts([self.entry("queued snapshot")]))
            var barrierCancelled = false
            let barrier = Task {
                do {
                    try await coordinator.waitUntilCurrent()
                    XCTFail("Stop must cancel the barrier")
                } catch is CancellationError {
                    barrierCancelled = true
                } catch {
                    XCTFail("Unexpected barrier failure: \(error)")
                }
            }
            await Task.yield()
            var stopped = false
            let stop = Task { await coordinator.stop(); stopped = true }
            try await self.waitUntil { barrierCancelled }
            XCTAssertFalse(stopped, "Stop must await the actual in-flight write before closeAll")
            await probe.release(0)
            try await self.waitUntil { stopped }
            await stop.value
            await barrier.value
            coordinator.submit(.transcripts([self.entry("after stop")]))
            coordinator.flush()
            do {
                try await coordinator.waitUntilCurrent()
                XCTFail("A stopped coordinator cannot reopen")
            } catch is CancellationError {}
            let calls = await probe.calls()
            XCTAssertEqual(calls.count, 1)
            XCTAssertEqual(refreshCount(), 0, "Late work must not refresh search during termination")
        }
    }

    func testFailedReconcileFinishesBarrierAndExplicitRetryUsesLatestSnapshot() async throws {
        try await self.withProbe(failingCalls: [0]) { coordinator, probe, refreshCount in
            coordinator.submit(.transcripts([self.entry("failed first snapshot")]))
            coordinator.flush()
            try await self.waitForCalls(1, in: probe)
            let latest = self.entry("latest retry snapshot")
            coordinator.submit(.transcripts([latest]))
            var failed = false
            let barrier = Task {
                do {
                    try await coordinator.waitUntilCurrent()
                    XCTFail("The first reconcile is intentionally unavailable")
                } catch SearchReconcileProbe.Failure.unavailable {
                    failed = true
                }
            }
            await Task.yield()
            await probe.release(0)
            try await self.waitUntil { failed }
            try await barrier.value
            XCTAssertEqual(refreshCount(), 0)
            var retried = false
            let retry = Task { try await coordinator.waitUntilCurrent(); retried = true }
            try await self.waitForCalls(2, in: probe)
            let calls = await probe.calls()
            XCTAssertEqual(calls[1].records.map(\.id), [latest.id], "Retry cannot replay an older snapshot over newer input")
            await probe.release(1)
            try await self.waitUntil { retried }
            try await retry.value
            try await self.waitUntil { refreshCount() == 1 }
        }
    }

    func testPreparationTimeoutFinishesPromptlyWithoutStartingAnotherWorker() async throws {
        try await self.withProbe(preparationTimeout: .milliseconds(50)) { coordinator, probe, _ in
            coordinator.submit(.transcripts([self.entry("temporarily slow snapshot")]))
            coordinator.flush()
            try await self.waitForCalls(1, in: probe)
            let start = ContinuousClock.now
            do {
                try await coordinator.waitUntilCurrent()
                XCTFail("The blocked writer must exceed the injected preparation deadline")
            } catch SearchIndexCoordinator.PreparationError.timedOut {}
            XCTAssertLessThan(start.duration(to: .now), .seconds(2))
            let before = await probe.calls()
            XCTAssertEqual(before.count, 1, "Timeout must not create another index worker")
            await probe.release(0)
            try await coordinator.waitUntilCurrent()
            let peak = await probe.maximumConcurrentCalls(.transcripts)
            XCTAssertEqual(peak, 1)
        }
    }

    func testCancellingOneBarrierDoesNotCancelTheSharedIndexWorkerOrOtherWaiter() async throws {
        try await self.withProbe { coordinator, probe, _ in
            coordinator.submit(.transcripts([self.entry("shared pending snapshot")]))
            coordinator.flush()
            try await self.waitForCalls(1, in: probe)
            var cancelled = false
            var survivorCompleted = false
            let first = Task {
                do {
                    try await coordinator.waitUntilCurrent()
                    XCTFail("This waiter was cancelled")
                } catch is CancellationError {
                    cancelled = true
                }
            }
            let survivor = Task { try await coordinator.waitUntilCurrent(); survivorCompleted = true }
            first.cancel()
            try await self.waitUntil { cancelled }
            try await first.value
            XCTAssertFalse(survivorCompleted)
            await probe.release(0)
            try await self.waitUntil { survivorCompleted }
            try await survivor.value
            let calls = await probe.calls()
            XCTAssertEqual(calls.count, 1)
        }
    }
}
