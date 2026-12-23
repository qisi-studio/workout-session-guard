import Foundation

/// Finished sessions on the recording device, kept until the other device confirms them.
/// It is a plain value: save it (it is `Codable`) after each change.
public struct SessionOutbox<Snapshot: Codable & Sendable>: Codable, Sendable {
    public enum AckResult: Sendable, Equatable {
        case cleared
        /// The other device took over and finished a later generation. Compare the two versions
        /// before calling `remove`: this device may hold sets the other one never received.
        case needsMerge
        case unknown
    }

    public private(set) var pending: [UUID: SessionMessage<Snapshot>] = [:]

    public init() {}

    public mutating func add(_ end: SessionMessage<Snapshot>) { pending[end.sessionID] = end }

    public mutating func acknowledge(_ ack: SessionAck) -> AckResult {
        guard let message = pending[ack.sessionID] else { return .unknown }
        guard message.epoch == ack.epoch else { return .needsMerge }
        pending[ack.sessionID] = nil
        return .cleared
    }

    public mutating func remove(_ sessionID: UUID) { pending[sessionID] = nil }
}
