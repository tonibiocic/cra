import Foundation

/// What an extension may see and do on a fake tab of the WebKit bridge (a spike), from its manifest, by Chrome's rules as
/// far as the bridge needs them. A tab's `url` and `title` need the `tabs` permission, a host permission for the page, or
/// activeTab on it. `scripting.executeScript`, `insertCSS` and `removeCSS` need a host permission for the frame, or
/// activeTab on the tab for a frame of the tab's origin. A host permission is a pattern of `host_permissions`, a host
/// pattern in `permissions` (manifest version 2), or a `matches` pattern of a content script, with its path ignored, as
/// Chrome ignores the path of a host permission. activeTab holds from the use of the extension's button or popup on a
/// page until the page commits a document of another origin (WebKitBridgeTabs.grantActiveTab).
public struct WebKitBridgePermissions: Equatable, Sendable {
    /// Chrome's error for a script or a style on a page the extension may not access.
    public static let cannotAccess = "Cannot access contents of the page. Extension manifest must request permission to access the respective host."

    public let tabs: Bool
    public let activeTab: Bool
    /// The host patterns, as WebKitBridgeScripts regular expressions.
    public let hosts: [String]

    public init(tabs: Bool = false, activeTab: Bool = false, hostPatterns: [String] = []) {
        self.tabs = tabs
        self.activeTab = activeTab
        hosts = hostPatterns.compactMap { WebKitBridgeScripts.patternRegex(Self.anyPath($0)) }
    }

    /// The permissions of a manifest.json.
    public init(manifest: WebKitBridgeValue) {
        let strings = { (v: WebKitBridgeValue?) in (v?.array ?? []).compactMap(\.string) }
        let permissions = strings(manifest["permissions"])
        let isHost = { (p: String) in p == "<all_urls>" || p.contains("://") }
        let scripts = (manifest["content_scripts"]?.array ?? []).flatMap { strings($0["matches"]) }
        self.init(tabs: permissions.contains("tabs"), activeTab: permissions.contains("activeTab"),
                  hostPatterns: strings(manifest["host_permissions"]) + permissions.filter(isHost) + scripts)
    }

    /// Whether a host permission covers `url`.
    public func hasHost(_ url: String) -> Bool {
        guard let u = WebKitBridgeScripts.normalized(url) else { return false }
        return hosts.contains { WebKitBridgeScripts.test($0, u) }
    }

    /// Whether the extension sees the `url` and `title` of a tab at `url`; `granted`: it holds activeTab on the tab.
    public func seesTab(_ url: String, granted: Bool) -> Bool {
        tabs || granted || hasHost(url)
    }

    /// Whether a script or a style may go into a frame at `url` of a tab at `tabURL`.
    public func mayScript(_ url: String, tabURL: String, granted: Bool) -> Bool {
        hasHost(url) || (granted && WebKitBridgeTabs.origin(url) == WebKitBridgeTabs.origin(tabURL))
    }

    /// A pattern with its path as `/*`: a host permission is for the whole host.
    private static func anyPath(_ pattern: String) -> String {
        guard let sep = pattern.range(of: "://"), let slash = pattern[sep.upperBound...].firstIndex(of: "/") else { return pattern }
        return String(pattern[..<slash]) + "/*"
    }
}
