import Foundation

// Keeps the Mac from going to sleep by itself while enabled and playing. The
// display still sleeps: that would take .idleDisplaySleepDisabled. Nothing
// on iOS. Main thread only.
final class SleepPreventer {
    var enabled = false {
        didSet { update() }
    }
    // Whether the set-up player plays
    var playing = false {
        didSet { update() }
    }

    #if os(macOS)
        private var activity: NSObjectProtocol?

        deinit {
            if let activity {
                ProcessInfo.processInfo.endActivity(activity)
            }
        }
    #endif

    private func update() {
        #if os(macOS)
            let active = enabled && playing
            if active, activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: .idleSystemSleepDisabled,
                    reason: "Playing audio"
                )
            } else if !active, let activity {
                ProcessInfo.processInfo.endActivity(activity)
                self.activity = nil
            }
        #endif
    }
}
