// Example only: type-checked, not a tested part of the package.
import Foundation
import WatchConnectivity
import WorkoutSessionGuard

struct WorkoutSnapshot: Codable, Sendable { var completedSets: Int }

final class WatchConnectivityReceiver: NSObject, WCSessionDelegate {
    private let queue: AsyncStream<Data>.Continuation
    private let worker: Task<Void, Never>

    init(sessionGuard: SessionGuard<WorkoutSnapshot>,
         handle: @escaping @Sendable (Outcome<WorkoutSnapshot>) async -> Void) {
        // One stream and one consumer keep the arrival order. A new Task per callback would not.
        let (stream, queue) = AsyncStream.makeStream(of: Data.self)
        self.queue = queue
        worker = Task {
            for await data in stream {
                do {
                    let message = try JSONDecoder().decode(SessionMessage<WorkoutSnapshot>.self, from: data)
                    await handle(try await sessionGuard.receive(message))
                } catch {
                    print("Message not applied: \(error)")
                }
            }
        }
        super.init()
    }

    deinit { queue.finish(); worker.cancel() }

    // Live and queued deliveries share the same path into the guard.
    func session(_ session: WCSession, didReceiveMessageData messageData: Data) { queue.yield(messageData) }
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let data = userInfo["message"] as? Data { queue.yield(data) }
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {}
    #if os(iOS)
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    #endif
}

/// WatchConnectivity calls `errorHandler` on a background queue. Creating the closure in a
/// nonisolated function keeps Swift 6 from treating it as main-actor code and trapping.
nonisolated func sendLive(_ data: Data) {
    WCSession.default.sendMessageData(data, replyHandler: nil) { error in
        print("Live send failed: \(error.localizedDescription)")
    }
}
