import CraCore
import Foundation
import Testing

/// Which `_locales` files answer chrome.i18n.getMessage on a bridged page.
struct WebKitBridgeLocaleTests {
    /// Chrome's order: the locale, its language, the default; each folder once, as it is named on disk.
    @Test func theChainIsTheLocaleItsLanguageAndTheDefault() {
        let folders = ["de", "en", "en_GB", "pt_BR"]
        #expect(WebKitBridgeLocale.chain(uiLocale: "en-GB", defaultLocale: "en", available: folders) == ["en_GB", "en"])
        #expect(WebKitBridgeLocale.chain(uiLocale: "en_US", defaultLocale: "en", available: folders) == ["en"])
        #expect(WebKitBridgeLocale.chain(uiLocale: "pt-BR", defaultLocale: "en", available: folders) == ["pt_BR", "en"])
        #expect(WebKitBridgeLocale.chain(uiLocale: "sr", defaultLocale: "de", available: folders) == ["de"])
        #expect(WebKitBridgeLocale.chain(uiLocale: "EN-gb", defaultLocale: nil, available: folders) == ["en_GB", "en"])
        #expect(WebKitBridgeLocale.chain(uiLocale: "fr", defaultLocale: nil, available: folders).isEmpty)
    }

    /// The first file that has a name wins, and names are case insensitive.
    @Test func theFirstFileWins() throws {
        let gb = try #require(WebKitBridgeLocale.decode(Data(#"{"Colour": {"message": "Colour"}}"#.utf8)))
        let en = try #require(WebKitBridgeLocale.decode(Data(#"{"colour": {"message": "Color"}, "hi": {"message": "Hello $who$", "placeholders": {"who": {"content": "$1"}}}}"#.utf8)))
        let merged = WebKitBridgeLocale.merge([gb, en])
        #expect(merged["colour"]?.message == "Colour")
        #expect(merged["hi"] == .init(message: "Hello $who$", placeholders: ["who": .init(content: "$1")]))
        #expect(WebKitBridgeLocale.decode(Data("[]".utf8)) == nil)
    }

    /// getUILanguage() has a hyphen, @@ui_locale an underscore.
    @Test func theLanguageAndTheLocaleMessage() {
        #expect(WebKitBridgeLocale.uiLanguage("en_US") == "en-US")
        #expect(WebKitBridgeLocale.uiLocaleMessage("en-US") == "en_US")
    }
}
