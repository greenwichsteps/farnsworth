import XCTest

/// Settings' rule 1 (founder, 2026-12-01; `SettingsView`'s header): a setting's description sits under
/// its own name, never in a section footer or a separate caption row in a font of its own. Every
/// footer the window had broke it (Keyboard shortcuts, Focus, Description, Reset Local Copy, Inbox
/// Categories, the signature rule, Notifications), so the Settings sources may hold none.
final class SettingsConsistencyTests: XCTestCase {
    private static let panes = ["SettingsView", "AccountsSettingsPane", "NotificationSettingsPane",
                                "SignatureSettingsPane", "VacationEditor", "LabelSettingsPane", "FilterSettingsPane",
                                "OtherAppsSection"]

    func testNoSettingsPaneUsesASectionFooter() throws {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FarnsworthUI/Views")
        for name in Self.panes {
            let text = try String(contentsOf: views.appendingPathComponent("\(name).swift"), encoding: .utf8)
            let code = text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            let footers = code.filter { $0.range(of: #"\}\s*footer:"#, options: .regularExpression) != nil }
            XCTAssertEqual(footers, [], "\(name) puts a description in a section footer")
        }
    }
}
