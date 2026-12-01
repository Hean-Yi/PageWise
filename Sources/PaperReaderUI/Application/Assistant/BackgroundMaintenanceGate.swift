import Foundation

/// Shared idle / Low Power Mode / foreground-work exclusion gate for background maintenance
/// sessions (`MemorySleepSession` and `NoteReviewSession`).
@MainActor
struct BackgroundMaintenanceGate {
    private(set) var foregroundWork = 0

    mutating func beginForegroundWork(interrupt: () -> Void) {
        foregroundWork += 1
        interrupt()
    }

    mutating func endForegroundWork() {
        foregroundWork = max(0, foregroundWork - 1)
    }

    func canRunAutomatically(
        reader: ReaderModel,
        nextCheck: Date,
        isLowPowerModeEnabled: Bool,
        now: Date = Date()
    ) -> Bool {
        foregroundWork == 0
            && now >= nextCheck
            && !reader.busyAI
            && !reader.isImporting
            && !isLowPowerModeEnabled
            && now.timeIntervalSince(reader.lastInteraction) >= 120
    }
}
