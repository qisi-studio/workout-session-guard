import Foundation

public struct GuardPolicy: Sendable {
    /// A `start` older than this is a leftover from a delivery queue, not a new workout.
    public var maxStartAge: TimeInterval
    /// How far the two device clocks may disagree.
    public var clockTolerance: TimeInterval
    /// How long the other device must be silent before a takeover is allowed.
    public var takeoverSilence: TimeInterval

    public init(maxStartAge: TimeInterval = 12 * 3600, clockTolerance: TimeInterval = 120,
                takeoverSilence: TimeInterval = 10) {
        self.maxStartAge = maxStartAge
        self.clockTolerance = clockTolerance
        self.takeoverSilence = takeoverSilence
    }
}

public enum SessionOwner: String, Codable, Sendable { case remote, local }

public struct ActiveSession<Snapshot: Codable & Sendable>: Codable, Sendable {
    public internal(set) var sessionID: UUID
    public internal(set) var startedAt: Date
    public internal(set) var owner: SessionOwner
    public internal(set) var epoch: Int
    public internal(set) var sequence: Int
    public internal(set) var lastReceivedAt: Date
    public internal(set) var snapshot: Snapshot

    public var ack: SessionAck { SessionAck(sessionID: sessionID, epoch: epoch) }
}

public enum Rejection: String, Sendable {
    case startTooOld, clockMismatch, olderSession, unknownSession, sessionClosed
    case duplicateOrOutOfOrder, takenOver, localSessionActive
}

public enum Outcome<Snapshot: Codable & Sendable>: Sendable {
    /// `replaced` is an earlier session whose `end` never arrived. Offer to save it; do not drop it.
    case started(ActiveSession<Snapshot>, replaced: ActiveSession<Snapshot>?)
    case updated(ActiveSession<Snapshot>)
    /// Store the session, call `markSaved`, then send `ack` back.
    case ended(ActiveSession<Snapshot>)
    /// Nothing changed, in memory or on disk. If `ack` is set, the earlier acknowledgement was
    /// probably lost: check that your history holds the session, store it if not, then send `ack`.
    case rejected(Rejection, ack: SessionAck?)
}

public enum TakeoverError: Error, Equatable { case noSession, alreadyLocal, remoteStillActive, notLocal }

/// Decides whether an incoming message may touch the current workout. Every channel (mirroring,
/// live messages, queued transfers, restore) must go through the same instance.
///
/// Each method checks, saves and then updates memory without suspending, so a message cannot be
/// checked against one session and written into another.
public actor SessionGuard<Snapshot: Codable & Sendable> {
    struct Closed: Codable { var startedAt: Date; var epoch: Int; var sequence: Int }
    struct State: Codable {
        var active: ActiveSession<Snapshot>?
        var closed: [UUID: Closed] = [:]
        var unsaved: [ActiveSession<Snapshot>] = []
        var newestStart: Date?
    }

    private var state: State
    private let fileURL: URL
    private let policy: GuardPolicy

    /// Restores the saved state. Throws if the file exists but cannot be read, so a damaged
    /// backup is never silently replaced by an empty one.
    public init(fileURL: URL, policy: GuardPolicy = GuardPolicy()) throws {
        self.fileURL = fileURL
        self.policy = policy
        if FileManager.default.fileExists(atPath: fileURL.path) {
            state = try JSONDecoder().decode(State.self, from: Data(contentsOf: fileURL))
        } else {
            state = State()
        }
    }

    public var active: ActiveSession<Snapshot>? { state.active }

    /// Closed sessions the app has not confirmed as stored, oldest first: finished here, finished
    /// on the other device, or replaced by a newer one. Check this at launch, since the app may
    /// have crashed between closing a session and storing it.
    public var unsaved: [ActiveSession<Snapshot>] { state.unsaved }

    /// Call this after your history holds the session (or the user chose to discard it).
    /// Until then the backup file keeps it.
    public func markSaved(_ sessionID: UUID) throws {
        guard state.unsaved.contains(where: { $0.sessionID == sessionID }) else { return }
        var next = state
        next.unsaved.removeAll { $0.sessionID == sessionID }
        try commit(next)
    }

    // MARK: Messages from the other device

    public func receive(_ message: SessionMessage<Snapshot>, now: Date = Date()) throws -> Outcome<Snapshot> {
        if let closed = state.closed[message.sessionID] {
            // Acknowledge again only if this ending holds nothing we have not seen.
            let resend = message.kind == .end && message.epoch == closed.epoch
                && message.sequence <= closed.sequence
            return .rejected(.sessionClosed,
                             ack: resend ? SessionAck(sessionID: message.sessionID, epoch: closed.epoch) : nil)
        }
        guard message.sentAt <= now + policy.clockTolerance,
              message.startedAt <= now + policy.clockTolerance,
              message.sentAt >= message.startedAt - policy.clockTolerance
        else { return .rejected(.clockMismatch, ack: nil) }

        return message.kind == .start ? try start(message, now: now) : try advance(message, now: now)
    }

    private func start(_ message: SessionMessage<Snapshot>, now: Date) throws -> Outcome<Snapshot> {
        if state.active?.sessionID == message.sessionID { return .rejected(.duplicateOrOutOfOrder, ack: nil) }
        guard now.timeIntervalSince(message.startedAt) <= policy.maxStartAge
        else { return .rejected(.startTooOld, ack: nil) }
        if let newest = state.newestStart, message.startedAt <= newest { return .rejected(.olderSession, ack: nil) }
        if state.active?.owner == .local { return .rejected(.localSessionActive, ack: nil) }

        var next = state
        let replaced = next.active
        if let replaced { close(replaced, in: &next, now: now) }
        let session = ActiveSession(sessionID: message.sessionID, startedAt: message.startedAt, owner: .remote,
                                    epoch: message.epoch, sequence: message.sequence,
                                    lastReceivedAt: now, snapshot: message.snapshot)
        next.active = session
        next.newestStart = message.startedAt
        try commit(next)
        return .started(session, replaced: replaced)
    }

    private func advance(_ message: SessionMessage<Snapshot>, now: Date) throws -> Outcome<Snapshot> {
        guard var session = state.active, session.sessionID == message.sessionID
        else { return .rejected(.unknownSession, ack: nil) }
        guard session.owner == .remote, message.epoch == session.epoch else { return .rejected(.takenOver, ack: nil) }
        guard message.sequence > session.sequence else { return .rejected(.duplicateOrOutOfOrder, ack: nil) }

        session.sequence = message.sequence
        session.lastReceivedAt = now
        session.snapshot = message.snapshot
        var next = state
        if message.kind == .end {
            close(session, in: &next, now: now)
            try commit(next)
            return .ended(session)
        }
        next.active = session
        try commit(next)
        return .updated(session)
    }

    // MARK: Taking over on this device

    /// Continues the same session here, keeping its ID and start time. Call this from a button:
    /// silence alone does not prove that the other device stopped recording.
    public func takeOver(now: Date = Date()) throws -> ActiveSession<Snapshot> {
        guard var session = state.active else { throw TakeoverError.noSession }
        guard session.owner == .remote else { throw TakeoverError.alreadyLocal }
        guard now.timeIntervalSince(session.lastReceivedAt) >= policy.takeoverSilence
        else { throw TakeoverError.remoteStillActive }
        session.owner = .local
        session.epoch += 1
        session.sequence = 0
        var next = state
        next.active = session
        try commit(next)
        return session
    }

    public func updateLocal(_ snapshot: Snapshot) throws {
        var session = try localSession()
        session.sequence += 1
        session.snapshot = snapshot
        var next = state
        next.active = session
        try commit(next)
    }

    /// Store the returned session, then call `markSaved`.
    public func finishLocal(now: Date = Date()) throws -> ActiveSession<Snapshot> {
        let session = try localSession()
        var next = state
        close(session, in: &next, now: now)
        try commit(next)
        return session
    }

    private func localSession() throws -> ActiveSession<Snapshot> {
        guard let session = state.active else { throw TakeoverError.noSession }
        guard session.owner == .local else { throw TakeoverError.notLocal }
        return session
    }

    // MARK: Storage

    private func close(_ session: ActiveSession<Snapshot>, in next: inout State, now: Date) {
        next.active = nil
        next.unsaved.append(session)
        next.closed[session.sessionID] = Closed(startedAt: session.startedAt, epoch: session.epoch,
                                                sequence: session.sequence)
        // Older entries can go: `maxStartAge` already blocks their `start`.
        let limit = policy.maxStartAge + policy.clockTolerance
        next.closed = next.closed.filter {
            $0.key == session.sessionID || now.timeIntervalSince($0.value.startedAt) <= limit
        }
    }

    /// Disk first: if saving fails, memory keeps the previous state too.
    private func commit(_ next: State) throws {
        try JSONEncoder().encode(next).write(to: fileURL, options: .atomic)
        state = next
    }
}
