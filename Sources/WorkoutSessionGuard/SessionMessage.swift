import Foundation

/// One message from the device that records the workout. Every update carries a full snapshot,
/// so losing a message never loses earlier sets.
public struct SessionMessage<Snapshot: Codable & Sendable>: Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case start, update, end }

    public var kind: Kind
    public var sessionID: UUID
    public var startedAt: Date
    /// Goes up by one each time the other device takes the session over.
    public var epoch: Int
    /// Goes up with every message the sender creates in this session.
    public var sequence: Int
    public var sentAt: Date
    public var snapshot: Snapshot

    public init(kind: Kind, sessionID: UUID, startedAt: Date, epoch: Int = 0,
                sequence: Int, sentAt: Date, snapshot: Snapshot) {
        self.kind = kind
        self.sessionID = sessionID
        self.startedAt = startedAt
        self.epoch = epoch
        self.sequence = sequence
        self.sentAt = sentAt
        self.snapshot = snapshot
    }
}

/// Sent back once a finished session is safely stored.
public struct SessionAck: Codable, Sendable, Equatable {
    public var sessionID: UUID
    public var epoch: Int

    public init(sessionID: UUID, epoch: Int) {
        self.sessionID = sessionID
        self.epoch = epoch
    }
}
