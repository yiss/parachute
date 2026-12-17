import Foundation

/// Logs whenever the main thread was blocked for more than 2 s: every step waits on it, so a stall
/// there shows up as a slow agent. The log line names how long it lasted.
enum MainThreadWatchdog {
    /// Only touched on the watchdog's queue.
    private final class Ping: @unchecked Sendable { var sent: Double? }
    nonisolated(unsafe) private static var timer: DispatchSourceTimer?

    static func start() {
        guard timer == nil else { return }
        let queue = DispatchQueue(label: "app.parachute.watchdog", qos: .utility)
        let ping = Ping()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 2, repeating: 0.5)
        t.setEventHandler {
            guard ping.sent == nil else { return }
            ping.sent = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async {
                queue.async {
                    if let sent = ping.sent, ProcessInfo.processInfo.systemUptime - sent > 2 {
                        AppLog.write("watchdog: main thread was blocked for \(Int((ProcessInfo.processInfo.systemUptime - sent) * 1000)) ms")
                    }
                    ping.sent = nil
                }
            }
        }
        t.resume()
        timer = t
    }
}
