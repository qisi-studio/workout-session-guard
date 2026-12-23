# WorkoutSessionGuard

A small Swift package for Apple Watch + iPhone workout apps. It solves two problems that appear after
the two devices already talk to each other:

1. **Old messages leaking into a new workout.** WatchConnectivity can deliver a queued message long after
   it was sent. Without a check, the end of workout A can end workout B.
2. **The watch dies mid-workout.** The phone continues the same session from the last snapshot, and the
   watch cannot overwrite it when it comes back.

Plain Foundation, Swift 6 strict concurrency, no dependencies. It does not start HealthKit sessions or send messages for you.

**中文简介**：给手表＋手机训练 App 用。防止上一场的旧消息混进这一场；手表没电时，手机接着同一场练，手表恢复后也不会覆盖手机的记录。

## Install

```swift
.package(url: "https://github.com/qisi-studio/workout-session-guard", branch: "main")
```

## Use

On the receiving device, create **one** guard and send every channel through it:

```swift
let sessionGuard = try SessionGuard<WorkoutSnapshot>(fileURL: backupURL)

switch try await sessionGuard.receive(message) {
case .started(let session, let replaced):   // `replaced`: an earlier workout whose end never arrived
    show(session); if let replaced { offerToSave(replaced) }   // then markSaved(replaced.sessionID)
case .updated(let session):
    show(session)
case .ended(let session):
    try saveToHistory(session)              // make this idempotent by session ID
    try await sessionGuard.markSaved(session.sessionID)
    send(session.ack)
case .rejected(_, let ack?):                // our first ack was probably lost
    try saveToHistoryIfMissing(message)
    send(ack)
case .rejected(let reason, nil):
    log(reason)
}
```

Taking over, from a button the user taps:

```swift
let session = try await sessionGuard.takeOver()
try await sessionGuard.updateLocal(newSnapshot)
let finished = try await sessionGuard.finishLocal()
try saveToHistory(finished)
try await sessionGuard.markSaved(finished.sessionID)
```

A closed session stays in the backup file until `markSaved`. At launch, store whatever a crash left behind:

```swift
for session in await sessionGuard.unsaved {
    try saveToHistory(session)
    try await sessionGuard.markSaved(session.sessionID)
}
```

On the recording device, keep finished sessions in a `SessionOutbox` and pass it each ack.
`.needsMerge` means the phone finished a later version: compare both before deleting anything.

[`Examples/WatchConnectivityReceiver.swift`](Examples/WatchConnectivityReceiver.swift) shows ordered delivery, and a
send function that avoids a Swift 6 crash when WatchConnectivity calls back on a background queue.

## Rules

| Check | Result |
|---|---|
| Session already closed | Rejected. An identical repeated end gets its ack again |
| `start` older than 12 h, or not newer than the latest known start | Rejected |
| Clocks disagree by more than 2 min | Rejected |
| Update without a known start | Rejected. Ask the sender to send `start` again |
| Same or lower sequence number | Rejected |
| Message from before a takeover | Rejected without an ack, so the sender keeps its copy |
| New `start` while this device is recording | Rejected |

A rejected message changes neither memory nor the backup file. State is written to disk before it is used,
so a restart continues from the last accepted message. The time limits are set in `GuardPolicy`.

## Limits

- It does not merge. If the watch kept recording while disconnected, your app decides how to combine the two versions.
- A silent watch may still be recording. That is why takeover should be the user's choice.
- Snapshots are stored as unencrypted JSON at the URL you choose. Set file protection and backup rules that suit health data.
- Tested with unit tests on macOS. The example is type-checked for iOS and watchOS; this package itself has not been run on real devices yet.

## Test

```bash
swift test
```

MIT licensed.
