import XCTest
@testable import Coura

// The security code is computed exactly as Android's computeFingerprintBlocks, so both phones show
// the same blocks (vector computed with Android's algorithm).
final class FingerprintTests: XCTestCase {
    func testSameBlocksAsAndroid() {
        XCTAssertEqual(FingerprintView.fingerprintBlocks("BQkeyTwo==", "BQkeyOne=="),
                       ["33399", "87880", "54475", "20808", "62174", "63186"])
        // Order of the two keys does not matter.
        XCTAssertEqual(FingerprintView.fingerprintBlocks("BQkeyOne==", "BQkeyTwo=="),
                       FingerprintView.fingerprintBlocks("BQkeyTwo==", "BQkeyOne=="))
    }
}
