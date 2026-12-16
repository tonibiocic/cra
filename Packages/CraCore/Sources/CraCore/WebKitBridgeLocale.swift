import Foundation

/// Which `_locales` files answer `chrome.i18n.getMessage` on a bridged WebKit page (the WebKit bridge, a spike). The
/// bridge answers it in the page, with no crossing: the app reads the files and puts the merged messages into the
/// bootstrap. Chrome's order: the browser's locale ("en_GB"), then its language ("en"), then the manifest's
/// `default_locale`. A name the first file lacks comes from the next.
public enum WebKitBridgeLocale {
    public struct Message: Codable, Equatable, Sendable {
        public var message: String
        public var placeholders: [String: Placeholder]?

        public init(message: String, placeholders: [String: Placeholder]? = nil) {
            self.message = message
            self.placeholders = placeholders
        }
    }

    public struct Placeholder: Codable, Equatable, Sendable {
        public var content: String
        public init(content: String) { self.content = content }
    }

    /// The `_locales` folders to read, most wanted first. `uiLocale`: Chromium's locale, "en-US" or "en_US". `available`:
    /// the extension's `_locales` folder names, matched without regard to case.
    public static func chain(uiLocale: String, defaultLocale: String?, available: [String]) -> [String] {
        let folder = uiLocale.replacingOccurrences(of: "-", with: "_")
        let language = String(folder.split(separator: "_").first ?? "")
        var out: [String] = []
        for want in [folder, language, defaultLocale ?? ""] where !want.isEmpty {
            if let have = available.first(where: { $0.caseInsensitiveCompare(want) == .orderedSame }), !out.contains(have) {
                out.append(have)
            }
        }
        return out
    }

    /// One messages.json; nil when it is not one.
    public static func decode(_ data: Data) -> [String: Message]? {
        try? JSONDecoder().decode([String: Message].self, from: data)
    }

    /// The messages of the chain's files, most wanted first, merged: the first file that has a name wins. Names are case
    /// insensitive in Chrome, so the keys come out in lower case.
    public static func merge(_ files: [[String: Message]]) -> [String: Message] {
        var out: [String: Message] = [:]
        for file in files {
            for (name, m) in file where out[name.lowercased()] == nil { out[name.lowercased()] = m }
        }
        return out
    }

    /// chrome.i18n.getUILanguage(): the locale with a hyphen ("en-US").
    public static func uiLanguage(_ uiLocale: String) -> String {
        uiLocale.replacingOccurrences(of: "_", with: "-")
    }

    /// The `@@ui_locale` message: the locale with an underscore ("en_US").
    public static func uiLocaleMessage(_ uiLocale: String) -> String {
        uiLocale.replacingOccurrences(of: "-", with: "_")
    }
}
