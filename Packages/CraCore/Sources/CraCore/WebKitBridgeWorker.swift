import Foundation

/// The rules for an extension's worker session on the WebKit bridge (a spike). Every call on the session has a 5 s
/// deadline for its round trip on the pipe: the evaluate's own answer, never the extension's late reply, which comes
/// through the binding and waits up to WebKitBridgeMessage.replyDeadline. A missed deadline makes the worker a suspect,
/// not a loss: the app looks it up, and the replies that wait fail only when the lookup finds it gone or replaced.
public enum WebKitBridgeWorker {
    /// The deadline of one call's round trip on the pipe, and of the lookup's check.
    public static let callDeadline: TimeInterval = 5

    /// What the lookup found after a call missed its deadline.
    public enum Verdict: Equatable, Sendable {
        /// The worker still answers on its session: it was only slow. Its waiting replies can still come.
        case alive
        /// Chromium lists no worker under the session's target.
        case gone
        /// The target is listed, but the session's shim does not answer: a new worker runs there, without the shim.
        case replaced
    }

    /// `listed`: Target.getTargets still lists the session's target. `shimAnswers`: an evaluate of the shim's version on
    /// the old session answered within the deadline. Measured on headless Chrome 159: a worker that stopped and started
    /// again keeps its targetId, and the old session's evaluate hangs or fails with "Cannot find context".
    public static func verdict(listed: Bool, shimAnswers: Bool) -> Verdict {
        guard listed else { return .gone }
        return shimAnswers ? .alive : .replaced
    }

    /// The attaches of one extension's worker in the last `window` seconds: at most `limit`. A worker that keeps dying
    /// waits for the oldest attach to leave the window.
    public struct AttachLimit: Equatable, Sendable {
        public static let limit = 3
        public static let window: TimeInterval = 60

        private var times: [TimeInterval] = []

        public init() {}

        /// The seconds to wait before an attach at `now`. Zero: attach now, and the attach is counted.
        public mutating func delay(now: TimeInterval) -> TimeInterval {
            times.removeAll { now - $0 >= Self.window }
            guard times.count >= Self.limit, let oldest = times.first else {
                times.append(now)
                return 0
            }
            return oldest + Self.window - now
        }
    }
}
