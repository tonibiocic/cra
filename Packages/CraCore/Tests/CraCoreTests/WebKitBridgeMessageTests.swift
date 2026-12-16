import CraCore
import Foundation
import Testing

/// The crossings of the WebKit bridge: one JSON text each, read once at the boundary.
struct WebKitBridgeMessageTests {
    private func page(_ json: String) -> Result<WebKitBridgeMessage.Envelope, WebKitBridgeMessage.Refusal> {
        WebKitBridgeMessage.decode(json, from: .page)
    }

    /// A page sends messages, ports, storage calls and its own events; the worker sends replies, calls, ports and
    /// storage.onChanged. Neither may send the other's kinds.
    @Test func eachSideSendsItsOwnKinds() {
        #expect(WebKitBridgeMessage.kinds(from: .page) == [.send, .connect, .portPost, .portClose, .storage, .event])
        #expect(WebKitBridgeMessage.kinds(from: .worker) == [.reply, .call, .connect, .portPost, .portClose, .event])
        #expect(page(#"{"kind":"send","body":"{\"a\":1}"}"#) == .success(.init(kind: .send, body: #"{"a":1}"#)))
        #expect(page(#"{"kind":"reply","id":1}"#) == .failure(.notAllowed("reply")), "a page cannot answer for the worker")
        #expect(page(#"{"kind":"call","id":1,"api":"tabs.get"}"#) == .failure(.notAllowed("call")))
        #expect(WebKitBridgeMessage.decode(#"{"kind":"send"}"#, from: .worker) == .failure(.notAllowed("send")))
        #expect(page(#"{"kind":"nonsense"}"#) == .failure(.notJSON))
        #expect(page("not json") == .failure(.notJSON))
    }

    /// Each kind carries the fields it needs.
    @Test func aKindNeedsItsFields() {
        #expect(page(#"{"kind":"connect","name":"x"}"#) == .failure(.missing("port")))
        #expect(page(#"{"kind":"port-post","port":"p1","body":"1"}"#) == .success(.init(kind: .portPost, port: "p1", body: "1")))
        #expect(page(#"{"kind":"storage","op":"get","body":"[]"}"#) == .failure(.missing("area")))
        #expect(page(#"{"kind":"storage","area":"local","op":"get"}"#) == .success(.init(kind: .storage, area: "local", op: "get")))
        #expect(WebKitBridgeMessage.decode(#"{"kind":"call","id":3}"#, from: .worker) == .failure(.missing("api")))
        #expect(WebKitBridgeMessage.decode(#"{"kind":"connect","port":"w1"}"#, from: .worker) == .failure(.missing("tabId")))
        #expect(WebKitBridgeMessage.decode(#"{"kind":"reply","id":3,"none":"no reply"}"#, from: .worker)
            == .success(.init(kind: .reply, id: 3, none: "no reply")))
    }

    /// A content script may send messages, open ports, and get, set, remove and clear in local, sync and session
    /// storage. Nothing else crosses.
    @Test func onlyTheAllowedCallsCross() {
        #expect(WebKitBridgeMessage.contentCalls.count == 2 + 3 * 4)
        #expect(page(#"{"kind":"storage","id":1,"area":"session","op":"clear"}"#).map(\.op) == .success("clear"))
        #expect(page(#"{"kind":"storage","id":1,"area":"local","op":"setAccessLevel"}"#) == .failure(.call("storage.local.setAccessLevel")))
        #expect(page(#"{"kind":"storage","id":1,"area":"managed","op":"get"}"#) == .failure(.call("storage.managed.get")))
        #expect(page(#"{"kind":"event","event":"hello"}"#).map(\.event) == .success("hello"))
        #expect(page(#"{"kind":"event","event":"storage.onChanged"}"#) == .failure(.notAllowed("event storage.onChanged")),
                "only the worker tells of storage changes")
    }

    /// A crossing over 8 MiB is refused before anything reads it.
    @Test func aCrossingOverTheCapIsRefused() {
        let filler = String(repeating: "a", count: WebKitBridgeMessage.cap)
        let big = #"{"kind":"send","body":"\#(filler)"}"#
        #expect(page(big) == .failure(.tooLarge(bytes: big.utf8.count)))
        let fits = #"{"kind":"send","body":"\#(filler.dropFirst(40))"}"#
        #expect(fits.utf8.count <= WebKitBridgeMessage.cap)
        #expect((try? page(fits).get())?.bytes == WebKitBridgeMessage.cap - 40)
    }

    /// A reply waits 300 s, because a listener can wait for Touch ID; then the page gets Chrome's own error.
    @Test func theDeadlineIsLongAndEndsInChromesError() {
        #expect(WebKitBridgeMessage.replyDeadline == 300)
        #expect(WebKitBridgeMessage.deadlineReply == .init(kind: .reply, error: "The message port closed before a response was received."))
        #expect(WebKitBridgeMessage.encode(WebKitBridgeMessage.deadlineReply)
            == #"{"error":"The message port closed before a response was received.","kind":"reply"}"#)
        #expect(WebKitBridgeMessage.deadlineLine(.send, extensionId: "abc", tabId: 2147483646)
            == "webkit bridge: send to abc from tab 2147483646 got no reply in 300 s")
    }

    /// A log line holds the kind, the bytes, the extension, the fake tab, the host and the time, and no body.
    @Test func aLogLineHoldsNoBody() {
        let e = WebKitBridgeMessage.Envelope(kind: .send, body: #"{"secret":"bridge-secret-7f3a"}"#)
        let line = WebKitBridgeMessage.logLine(e.kind, bytes: e.bytes, extensionId: "abc", tabId: 2147483646, host: "localhost", ms: 4)
        #expect(line == "webkit bridge: send 31 B abc tab 2147483646 localhost 4 ms")
        #expect(!line.contains("bridge-secret-7f3a"))
        #expect(WebKitBridgeMessage.logLine("deliver tabs.sendMessage", bytes: 12, extensionId: "abc", tabId: 2147483646, host: "localhost", ms: 7)
            == "webkit bridge: deliver tabs.sendMessage 12 B abc tab 2147483646 localhost 7 ms", "a worker's delivery, for the trace")
    }

    /// The log names the first 20 CSP violations of a document, then says once that it stops, then names none: a page
    /// cannot fill the log. A directive's name keeps letters and hyphens only.
    @Test func cspViolationsHaveALimitInTheLog() {
        let line = { (n: Int, d: String?) in WebKitBridgeMessage.cspLine(directive: d, count: n, host: "localhost", extensionId: "abc") }
        #expect(line(1, "style-src-elem") == "webkit bridge: csp violation style-src-elem on localhost for abc")
        #expect(line(2, "script-src 'self' https://x?q=1") == "webkit bridge: csp violation script-srcselfhttpsxq on localhost for abc")
        #expect(line(3, nil) == "webkit bridge: csp violation ? on localhost for abc")
        #expect(line(20, "img-src") != nil)
        #expect(line(21, "img-src") == "webkit bridge: csp violations on localhost for abc: more than 20 in one document, the rest not logged")
        #expect(line(22, "img-src") == nil && line(500, "img-src") == nil)
    }

    /// The JSON values of the app's answers keep whole numbers whole, so a tab id is a number the worker can compare.
    @Test func valuesKeepWholeNumbersWhole() {
        #expect(WebKitBridgeValue(2147483646).text == "2147483646")
        #expect(WebKitBridgeValue.parse(#"{"b":[1,2.5,null,true,"x"]}"#)?.text == #"{"b":[1,2.5,null,true,"x"]}"#)
        #expect(WebKitBridgeValue.parse("\"https://a.example/\"") == .string("https://a.example/"))
        #expect(WebKitBridgeValue.parse("{") == nil)
    }
}
