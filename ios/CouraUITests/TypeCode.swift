import XCTest

extension XCUIElement {
    // Types a recovery code and checks what the field holds: on a busy CI machine the simulator's
    // keyboard sometimes swaps letters ("S94T" became "T4S9"), which is a different, valid code.
    // Typed in groups of four, cleared and typed again when it came out wrong.
    func typeCode(_ code: String) {
        let wanted = code.uppercased().filter { $0.isLetter || $0.isNumber }
        for _ in 0..<3 {
            for group in code.split(separator: "-") { typeText(String(group)) }
            let got = ((value as? String) ?? "").uppercased().filter { $0.isLetter || $0.isNumber }
            if got == wanted { return }
            let length = ((value as? String) ?? "").count
            typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: length + 2))
        }
        XCTFail("the recovery code could not be typed as it is")
    }
}
