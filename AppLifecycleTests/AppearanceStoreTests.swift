import Observation
import SwiftUI
import XCTest
@testable import HausXMPP

@MainActor
final class AppearanceStoreTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "AppearanceStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        try await super.tearDown()
    }

    func testReadsAndWritesTheExistingKeys() {
        defaults.set("rose", forKey: "accentTheme")
        defaults.set("dark", forKey: "appearanceMode")
        let store = AppearanceStore(defaults: defaults)
        XCTAssertEqual(store.accent, .rose, "a stored preference survives the move to the store")
        XCTAssertEqual(store.mode, "dark")
        XCTAssertEqual(store.interfaceStyle, .dark)

        store.accent = .crab
        store.mode = "light"
        XCTAssertEqual(defaults.string(forKey: "accentTheme"), "crab")
        XCTAssertEqual(defaults.string(forKey: "appearanceMode"), "light")
        XCTAssertEqual(AppearanceStore(defaults: defaults).accent, .crab, "the next launch reads the new choice")
    }

    func testUnknownStoredValuesFallBack() {
        defaults.set("plaid", forKey: "accentTheme")
        defaults.set("sepia", forKey: "appearanceMode")
        let store = AppearanceStore(defaults: defaults)
        XCTAssertEqual(store.accent, .indigo)
        XCTAssertEqual(store.mode, "automatic")
    }

    func testCurrentResolvesThroughTheSharedStore() {
        let shared = AppearanceStore.shared
        let original = shared.accent
        // The shared store writes to the standard defaults; put the raw key back as it was, absent included.
        let stored = UserDefaults.standard.object(forKey: AccentTheme.storageKey)
        defer {
            shared.accent = original
            if let stored { UserDefaults.standard.set(stored, forKey: AccentTheme.storageKey) }
            else { UserDefaults.standard.removeObject(forKey: AccentTheme.storageKey) }
        }
        shared.accent = .sky
        XCTAssertEqual(AccentTheme.current, .sky)
        let changed = Flag()
        withObservationTracking { _ = AccentTheme.current } onChange: { changed.set() }
        shared.accent = .graphite
        XCTAssertTrue(changed.value, "UIKit and SwiftUI call sites of AccentTheme.current are observed")
    }

    func testOwnColoursKeepTheirContrast() {
        // Enough names to reach every avatar hue.
        let names = (0..<100).map { "contact\($0)@example.org" }
        for style in [UIUserInterfaceStyle.light, .dark] {
            for theme in AccentTheme.allCases {
                XCTAssertGreaterThanOrEqual(contrast(theme.bubbleText, theme.bubble, style), 4.5, "\(theme) bubble text, style \(style.rawValue)")
                XCTAssertGreaterThanOrEqual(contrast(theme.buttonText, theme.buttonFill, style), 4.5, "\(theme) button, style \(style.rawValue)")
            }
            let initials = names.map { contrast(.white, AvatarPalette.color(for: $0), style) }
            XCTAssertGreaterThanOrEqual(initials.min() ?? 0, 3, "Initials on avatars")
            // The Mac's dark timeline, lighter than the iPhone's black.
            let timeline = style == .light ? UIColor.white : UIColor(white: 0.118, alpha: 1)
            let authors = names.map { contrast(AvatarPalette.textColor(for: $0), timeline, style) }
            XCTAssertGreaterThanOrEqual(authors.min() ?? 0, 4.5, "Sender names, style \(style.rawValue)")
        }
    }

    // WCAG 2 contrast ratio.
    private func contrast(_ first: UIColor, _ second: UIColor, _ style: UIUserInterfaceStyle) -> CGFloat {
        func luminance(_ color: UIColor) -> CGFloat {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
            color.resolvedColor(with: UITraitCollection(userInterfaceStyle: style)).getRed(&red, green: &green, blue: &blue, alpha: nil)
            let linear = [red, green, blue].map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        let pair = [luminance(first), luminance(second)].sorted()
        return (pair[1] + 0.05) / (pair[0] + 0.05)
    }
}

// `withObservationTracking` calls back synchronously on the mutating thread (main, here).
private final class Flag: @unchecked Sendable {
    private(set) var value = false
    func set() { value = true }
}
