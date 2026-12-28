import XCTest
import UIKit

// Android's FLAG_SECURE: a screenshot of COURA shows nothing of it, and the app still works.
final class ScreenGuardTests: XCTestCase {
    // Mean brightness (0…1) of a screenshot, from a small copy of it.
    private func brightness(_ image: UIImage) -> Double {
        guard let cg = image.cgImage else { return 1 }
        let w = 12, h = 24
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 1 }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0
        for i in stride(from: 0, to: px.count, by: 4) { sum += (Double(px[i]) + Double(px[i + 1]) + Double(px[i + 2])) / 765 }
        return sum / Double(w * h)
    }

    func testScreenshotsShowNothing() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-uitestReset", "-uitestScreenGuard"]
        app.launch()
        XCTAssertTrue(app.buttons["haveAccount"].waitForExistence(timeout: 20), "the welcome screen is there")
        sleep(2)
        let b = brightness(XCUIScreen.main.screenshot().image)
        print("SCREEN GUARD BRIGHTNESS: \(b)")
        // The welcome screen is white: a protected capture is (almost) black.
        XCTAssertLessThan(b, 0.15, "a screenshot shows nothing of COURA")
        // Touches still reach the app.
        app.buttons["haveAccount"].tap()
        XCTAssertTrue(app.textFields["codeField"].waitForExistence(timeout: 10), "the app still answers")
    }
}
