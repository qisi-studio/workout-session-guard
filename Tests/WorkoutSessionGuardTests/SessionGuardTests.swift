import Foundation
import Testing
@testable import WorkoutSessionGuard

typealias Message = SessionMessage<[String]>
let t0 = Date(timeIntervalSince1970: 1_800_000_000)

struct Fixture {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("guard-\(UUID()).json")
    func make() throws -> SessionGuard<[String]> { try SessionGuard(fileURL: url) }
    func saved() throws -> Data { try Data(contentsOf: url) }
}

func msg(_ kind: Message.Kind, _ id: UUID, start: TimeInterval = 0, seq: Int, epoch: Int = 0,
         at: TimeInterval, _ sets: [String] = []) -> Message {
    Message(kind: kind, sessionID: id, startedAt: t0 + start, epoch: epoch, sequence: seq, sentAt: t0 + at, snapshot: sets)
}

func rejection(_ outcome: Outcome<[String]>) -> Rejection? {
    if case .rejected(let reason, _) = outcome { reason } else { nil }
}

@Suite struct SessionGuardTests {
    let a = UUID(), b = UUID(), f = Fixture()

    @Test func lateMessagesFromAFinishedSessionCannotTouchTheNextOne() async throws {
        let g = try f.make()
        _ = try await g.receive(msg(.start, a, seq: 0, at: 0), now: t0)
        _ = try await g.receive(msg(.end, a, seq: 5, at: 60, ["a1"]), now: t0 + 60)
        _ = try await g.receive(msg(.start, b, start: 100, seq: 0, at: 100, ["b0"]), now: t0 + 100)
        let before = try f.saved()
        for late in [msg(.start, a, seq: 0, at: 0), msg(.update, a, seq: 4, at: 50, ["a"]), msg(.end, a, seq: 5, at: 60, ["a1"])] {
            #expect(rejection(try await g.receive(late, now: t0 + 110)) == .sessionClosed)
        }
        #expect(try f.saved() == before)
        let active = await g.active
        #expect(active?.sessionID == b && active?.snapshot == ["b0"] && active?.lastReceivedAt == t0 + 100)
    }

    @Test func repeatedEndIsStoredOnceButAcknowledgedAgain() async throws {
        let g = try f.make()
        _ = try await g.receive(msg(.start, a, seq: 0, at: 0), now: t0)
        let end = msg(.end, a, seq: 1, at: 10, ["x"])
        guard case .ended(let done) = try await g.receive(end, now: t0 + 10) else { Issue.record("not ended"); return }
        #expect(done.snapshot == ["x"])
        guard case .rejected(.sessionClosed, let ack) = try await g.receive(end, now: t0 + 11) else { Issue.record("not rejected"); return }
        #expect(ack == done.ack)
    }

    @Test func duplicatesAndReorderedUpdatesAreIgnored() async throws {
        let g = try f.make()
        _ = try await g.receive(msg(.start, a, seq: 0, at: 0), now: t0)
        _ = try await g.receive(msg(.update, a, seq: 3, at: 30, ["1", "2"]), now: t0 + 30)
        for seq in [3, 2] {
            #expect(rejection(try await g.receive(msg(.update, a, seq: seq, at: 20, ["1"]), now: t0 + 31)) == .duplicateOrOutOfOrder)
        }
        #expect(await g.active?.snapshot == ["1", "2"])
    }

    @Test func oldQueuedStartDoesNotRevive() async throws {
        let g = try f.make()
        #expect(rejection(try await g.receive(msg(.start, a, seq: 0, at: 0), now: t0 + 13 * 3600)) == .startTooOld)
        _ = try await g.receive(msg(.start, b, start: 100, seq: 0, at: 100), now: t0 + 100)
        _ = try await g.receive(msg(.end, b, start: 100, seq: 1, at: 200), now: t0 + 200)
        #expect(rejection(try await g.receive(msg(.start, a, seq: 0, at: 0), now: t0 + 201)) == .olderSession)
        #expect(await g.active == nil)
    }

    @Test func updatesNeedAStartAndSaneClocks() async throws {
        let g = try f.make()
        #expect(rejection(try await g.receive(msg(.update, a, seq: 1, at: 1), now: t0 + 1)) == .unknownSession)
        #expect(rejection(try await g.receive(msg(.start, a, start: 999, seq: 0, at: 999), now: t0)) == .clockMismatch)
        #expect(rejection(try await g.receive(msg(.start, a, start: 999, seq: 0, at: 0), now: t0 + 999)) == .clockMismatch)
    }

    @Test func newerSessionReturnsTheUnfinishedOne() async throws {
        let g = try f.make()
        _ = try await g.receive(msg(.start, a, seq: 0, at: 0, ["kept"]), now: t0)
        guard case .started(let now, let old) = try await g.receive(msg(.start, b, start: 50, seq: 0, at: 50), now: t0 + 50)
        else { Issue.record("not started"); return }
        #expect(now.sessionID == b && old?.snapshot == ["kept"])
    }

    @Test func lateEndOfAReplacedSessionIsNotAcknowledged() async throws {
        let g = try f.make()
        _ = try await g.receive(msg(.start, a, seq: 0, at: 0, ["1"]), now: t0)
        _ = try await g.receive(msg(.start, b, start: 50, seq: 0, at: 50), now: t0 + 50)
        // This ending holds a set we never saw. An ack would let the watch delete it.
        guard case .rejected(.sessionClosed, ack: nil) = try await g.receive(msg(.end, a, seq: 4, at: 40, ["1", "2"]), now: t0 + 60)
        else { Issue.record("unseen data was acknowledged"); return }
    }

    @Test func takeoverSurvivesRestartAndFencesOffTheWatch() async throws {
        let g = try f.make()
        _ = try await g.receive(msg(.start, a, seq: 0, at: 0), now: t0)
        _ = try await g.receive(msg(.update, a, seq: 7, at: 20, ["1"]), now: t0 + 20)
        await #expect(throws: TakeoverError.remoteStillActive) { try await g.takeOver(now: t0 + 25) }
        await #expect(throws: TakeoverError.notLocal) { try await g.updateLocal([]) }

        let restarted = try f.make()
        let mine = try await restarted.takeOver(now: t0 + 60)
        #expect(mine.sessionID == a && mine.startedAt == t0 && mine.epoch == 1 && mine.snapshot == ["1"])
        try await restarted.updateLocal(["1", "2"])

        let again = try f.make()
        #expect(rejection(try await again.receive(msg(.update, a, seq: 8, at: 70, ["old"]), now: t0 + 70)) == .takenOver)
        #expect(rejection(try await again.receive(msg(.end, a, seq: 9, at: 71, ["old"]), now: t0 + 71)) == .takenOver)
        #expect(rejection(try await again.receive(msg(.start, b, start: 80, seq: 0, at: 80), now: t0 + 80)) == .localSessionActive)
        let done = try await again.finishLocal(now: t0 + 90)
        #expect(done.snapshot == ["1", "2"])

        // The watch returns with its own ending: rejected without an ack, so it keeps its copy.
        guard case .rejected(.sessionClosed, ack: nil) = try await again.receive(msg(.end, a, seq: 9, at: 71, ["1", "w"]), now: t0 + 95)
        else { Issue.record("late end was acknowledged"); return }
    }

    @Test func finishedSessionSurvivesACrashUntilMarkedSaved() async throws {
        let g = try f.make()
        _ = try await g.receive(msg(.start, a, seq: 0, at: 0, ["1"]), now: t0)
        _ = try await g.takeOver(now: t0 + 60)
        try await g.updateLocal(["1", "2"])
        _ = try await g.finishLocal(now: t0 + 90)

        let restarted = try f.make()   // crashed before the app stored it
        #expect(await restarted.active == nil)
        #expect(await restarted.unsaved.map(\.snapshot) == [["1", "2"]])
        try await restarted.markSaved(b)
        #expect(await restarted.unsaved.count == 1)
        try await restarted.markSaved(a)
        #expect(await (try f.make()).unsaved.isEmpty)
    }

    @Test func replacedAndRemotelyEndedSessionsSurviveACrash() async throws {
        let g = try f.make()
        _ = try await g.receive(msg(.start, a, seq: 0, at: 0, ["kept"]), now: t0)
        _ = try await g.receive(msg(.start, b, start: 50, seq: 0, at: 50), now: t0 + 50)
        let end = msg(.end, b, start: 50, seq: 1, at: 70, ["done"])
        _ = try await g.receive(end, now: t0 + 70)
        _ = try await g.receive(end, now: t0 + 71)

        let restarted = try f.make()
        #expect(await restarted.unsaved.map(\.sessionID) == [a, b])
        #expect(await restarted.unsaved.map(\.snapshot) == [["kept"], ["done"]])
    }

    @Test func failedSaveChangesNothing() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-\(UUID())/state.json")
        let g = try SessionGuard<[String]>(fileURL: missing)
        await #expect(throws: (any Error).self) { _ = try await g.receive(msg(.start, a, seq: 0, at: 0), now: t0) }
        #expect(await g.active == nil)
    }

    @Test func damagedFileIsReportedNotReplaced() throws {
        try Data("broken".utf8).write(to: f.url)
        #expect(throws: (any Error).self) { try f.make() }
        #expect(try f.saved() == Data("broken".utf8))
    }

    @Test func concurrentDeliveryNeverMovesBackwards() async throws {
        let g = try f.make()
        _ = try await g.receive(msg(.start, a, seq: 0, at: 0), now: t0)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for seq in (1...200).shuffled() {
                group.addTask { [a] in _ = try await g.receive(msg(.update, a, seq: seq, at: 1, ["\(seq)"]), now: t0 + 1) }
            }
            try await group.waitForAll()
        }
        #expect(await g.active?.sequence == 200)
        #expect(await g.active?.snapshot == ["200"])
    }

    @Test func ackClearsOnlyTheSameSessionAndGeneration() {
        var outbox = SessionOutbox<[String]>()
        outbox.add(msg(.end, a, seq: 1, at: 1)); outbox.add(msg(.end, b, start: 5, seq: 1, at: 6))
        #expect(outbox.acknowledge(SessionAck(sessionID: UUID(), epoch: 0)) == .unknown)
        #expect(outbox.acknowledge(SessionAck(sessionID: a, epoch: 1)) == .needsMerge)
        #expect(outbox.pending.count == 2)
        #expect(outbox.acknowledge(SessionAck(sessionID: a, epoch: 0)) == .cleared)
        #expect(Array(outbox.pending.keys) == [b])
    }
}
