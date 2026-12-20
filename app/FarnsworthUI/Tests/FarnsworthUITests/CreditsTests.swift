import XCTest

/// Farnsworth > About shows `app/Farnsworth/Credits.rtf`: the licenses of the code the app carries, which ask
/// for their notices in every copy. A package added without its notice fails here.
final class CreditsTests: XCTestCase {
    func testEveryPackageTheAppCarriesIsCredited() throws {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        var packages: Set<String> = []
        for manifest in ["project.yml", "FarnsworthUI/Package.swift", "../foundation/FarnsworthKit/Package.swift"] {
            let text = try String(contentsOf: app.appendingPathComponent(manifest), encoding: .utf8)
            for match in text.matches(of: #/https://github\.com/[\w-]+/([A-Za-z]+)/#) { packages.insert(String(match.1)) }
        }
        XCTAssertEqual(packages, ["GRDB", "Sparkle"], "a new package needs its notice in Credits.rtf")
        let rtf = try Data(contentsOf: app.appendingPathComponent("Farnsworth/Credits.rtf"))
        let credits = try NSAttributedString(data: rtf, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                             documentAttributes: nil).string
        for package in packages { XCTAssertTrue(credits.contains(package), "\(package) is not credited") }
        XCTAssertTrue(credits.contains("Permission is hereby granted, free of charge"), "the MIT text itself")
        XCTAssertTrue(credits.contains("GNU General Public License"))
        XCTAssertTrue(credits.contains("github.com/greenwichsteps/farnsworth"), "where the source is")
    }
}
