import XCTest
@testable import Coura

// Singular and plural as Android's <plurals> (Localizable.stringsdict): French "one" also covers 0.
final class PluralTests: XCTestCase {
    private func table(_ code: String) throws -> Bundle {
        let app = Bundle(for: TorService.self)
        let path = try XCTUnwrap(app.path(forResource: code, ofType: "lproj"), "no " + code + ".lproj")
        return try XCTUnwrap(Bundle(path: path))
    }

    func testFrenchPlurals() throws {
        let fr = try table("fr"), loc = Locale(identifier: "fr_FR")
        let n0 = 0, n1 = 1, n2 = 2, left = 1, others = 1, many = 3
        XCTAssertEqual(String(localized: "\(n1) voters", bundle: fr, locale: loc), "1 votant")
        XCTAssertEqual(String(localized: "\(n0) voters", bundle: fr, locale: loc), "0 votant")
        XCTAssertEqual(String(localized: "\(n2) voters", bundle: fr, locale: loc), "2 votants")
        XCTAssertEqual(String(localized: "You can add \(left) more answers.", bundle: fr, locale: loc), "Encore 1 réponse possible.")
        XCTAssertEqual(String(localized: "\(n2) selected", bundle: fr, locale: loc), "2 sélectionnés")
        XCTAssertEqual(String(localized: "\(n1) selected", bundle: fr, locale: loc), "1 sélectionné")
        XCTAssertEqual(String(localized: "\("Alice, Bob") and \(others) others", bundle: fr, locale: loc), "Alice, Bob et 1 autre")
        XCTAssertEqual(String(localized: "\("Alice, Bob") and \(many) others", bundle: fr, locale: loc), "Alice, Bob et 3 autres")
    }

    func testEnglishPlurals() throws {
        let en = try table("en"), loc = Locale(identifier: "en_US")
        let n1 = 1, n2 = 2, overdue = 1
        XCTAssertEqual(String(localized: "\(n1) voters", bundle: en, locale: loc), "1 voter")
        XCTAssertEqual(String(localized: "\(n2) voters", bundle: en, locale: loc), "2 voters")
        XCTAssertEqual(String(localized: "\(overdue) overdue tasks", bundle: en, locale: loc), "1 overdue task")
        XCTAssertEqual(String(localized: "\(n1) photos", bundle: en, locale: loc), "1 photo")
        XCTAssertEqual(String(localized: "\(n2) photos", bundle: en, locale: loc), "2 photos")
    }
}
