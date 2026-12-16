import CraCore
import Foundation
import Testing

/// The rules for an extension's worker session on the WebKit bridge: what a missed deadline means, and how often a
/// worker that keeps dying is attached again.
struct WebKitBridgeWorkerTests {
    /// A call that missed its 5 s deadline fails the waiting replies only when the lookup finds the worker gone or
    /// replaced. A worker that only was slow, as one that waits for Touch ID can look, keeps them.
    @Test func aMissedDeadlineFailsTheRepliesOnlyForAWorkerThatIsGone() {
        #expect(WebKitBridgeWorker.callDeadline == 5)
        #expect(WebKitBridgeWorker.verdict(listed: true, shimAnswers: true) == .alive)
        #expect(WebKitBridgeWorker.verdict(listed: true, shimAnswers: false) == .replaced)
        #expect(WebKitBridgeWorker.verdict(listed: false, shimAnswers: false) == .gone)
        #expect(WebKitBridgeWorker.verdict(listed: false, shimAnswers: true) == .gone)
        #expect(WebKitBridgeWorker.callDeadline < WebKitBridgeMessage.replyDeadline, "a late reply has its own, longer deadline")
    }

    /// Three attaches in a minute go at once; the fourth waits until the first is a minute old, and the counting goes on
    /// from there.
    @Test func aWorkerThatKeepsDyingIsAttachedAtMostThreeTimesAMinute() {
        var limit = WebKitBridgeWorker.AttachLimit()
        #expect(limit.delay(now: 0) == 0)
        #expect(limit.delay(now: 10) == 0)
        #expect(limit.delay(now: 20) == 0)
        #expect(limit.delay(now: 30) == 30, "the fourth waits for the first to leave the minute")
        #expect(limit.delay(now: 59) == 1, "a wait is not counted as an attach")
        #expect(limit.delay(now: 60) == 0)
        #expect(limit.delay(now: 61) == 9)
        #expect(limit.delay(now: 200) == 0, "after a quiet minute, at once again")
    }
}
