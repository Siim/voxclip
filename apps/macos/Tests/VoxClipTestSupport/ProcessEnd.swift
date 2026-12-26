import Darwin
import Foundation

extension Process {
    /// Waits until the program has ended, at most `seconds`, and says whether it has. Use it in tests instead of
    /// `waitUntilExit`, which runs the calling thread's run loop and can miss the end of a program that exits at that
    /// moment: hosted run 51830082909 waited 6 min in it for a stand-in server that was already gone.
    @discardableResult package func ended(within seconds: Double = 60) -> Bool {
        let start = ContinuousClock.now
        while isRunning, start.duration(to: .now) < .seconds(seconds) { usleep(10_000) }
        return !isRunning
    }
}
