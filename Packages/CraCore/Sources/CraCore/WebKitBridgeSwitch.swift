import Foundation

/// Which extensions the WebKit bridge serves (a spike, off unless CRA_WEBKIT_BRIDGE is set). The bridge lets the content
/// scripts of an extension run on a WebKit page and talk to the Chromium copy of that extension, which Cra already runs.
/// It reads CRA_WEBKIT_EXTENSIONS too, the switch of the other spike, which loads extensions into WebKit itself
/// (WKWebExtensionController): an extension that way takes is not bridged as well, so one build holds both ways.
public enum WebKitBridgeSwitch {
    public enum Value: Equatable, Sendable { case off, all, only(Set<String>) }

    /// 1Password: the bridge's case, and what CRA_WEBKIT_BRIDGE=1 serves.
    public static let onePassword = "aeblfdkhhhdcdjpifhhbdiojplfjncoa"
    /// What CRA_WEBKIT_EXTENSIONS=1 loads into WebKit: 1Password and uBlock Origin Lite.
    public static let webKitSpikePair: Set<String> = [onePassword, "ddkjiahejlhfcafbddmgiahcphecmpfh"]

    /// CRA_WEBKIT_BRIDGE. nil, "" or "0": off. "1": 1Password. "all": every turned-on extension with content scripts.
    /// Anything else: a comma list of ids.
    public static func parse(_ env: String?) -> Value {
        parse(env, one: [onePassword])
    }

    /// CRA_WEBKIT_EXTENSIONS, in the other spike's grammar: the same, but "1" is its pair.
    public static func parseWebKitExtensions(_ env: String?) -> Value {
        parse(env, one: webKitSpikePair)
    }

    private static func parse(_ env: String?, one: Set<String>) -> Value {
        let value = (env ?? "").trimmingCharacters(in: .whitespaces)
        switch value {
        case "", "0": return .off
        case "1": return .only(one)
        case "all": return .all
        default:
            let ids = Set(value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
            return ids.isEmpty ? .off : .only(ids)
        }
    }

    /// The ids the bridge serves, in id order, and one log line for each one it leaves out and why.
    public struct Decision: Equatable, Sendable {
        public let ids: [String]
        public let lines: [String]
    }

    /// `candidates`: the profile's turned-on extensions that have content scripts. W's "all" turns the bridge off; an id
    /// that W takes is skipped, with a line that names it.
    public static func resolve(bridge: String?, webKitExtensions: String?, candidates: [String]) -> Decision {
        let on = parse(bridge)
        guard on != .off else { return Decision(ids: [], lines: ["webkit bridge: off"]) }
        let w = parseWebKitExtensions(webKitExtensions)
        if w == .all {
            return Decision(ids: [], lines: ["webkit bridge: off, because CRA_WEBKIT_EXTENSIONS=all loads every extension in WebKit"])
        }
        let have = Set(candidates)
        var lines: [String] = []
        var wanted: Set<String>
        switch on {
        case .off: wanted = []
        case .all: wanted = have
        case .only(let ids):
            wanted = ids.intersection(have)
            for id in ids.subtracting(have).sorted() {
                lines.append("webkit bridge: skips \(id), which is not turned on or has no content scripts")
            }
        }
        if case .only(let taken) = w {
            for id in wanted.intersection(taken).sorted() {
                lines.append("webkit bridge: skips \(id), which CRA_WEBKIT_EXTENSIONS loads in WebKit")
            }
            wanted.subtract(taken)
        }
        return Decision(ids: wanted.sorted(), lines: lines)
    }
}
