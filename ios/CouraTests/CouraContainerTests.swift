import XCTest
@testable import Coura

// The .coura container: what is sealed opens again with the same key, under its name and type,
// and a wrong key opens nothing.
final class CouraContainerTests: XCTestCase {
    private func temp(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + name)
    }

    func testRoundTripSmallAndMultiChunk() throws {
        for size in [0, 10, CouraContainer.chunkSize - 30, CouraContainer.chunkSize * 2 + 123] {
            let plain = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            let input = temp("photo.jpg")
            try plain.write(to: input)
            let sealed = temp("photo.coura")
            try CouraContainer.encrypt(password: "S3cret-key!", input: input, name: "photo.jpg", mime: "image/jpeg", output: sealed)
            XCTAssertTrue(CouraContainer.isCoura(sealed))
            let outDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let opened = try CouraContainer.decrypt(password: "S3cret-key!", input: sealed, outputDir: outDir)
            XCTAssertEqual(opened.name, "photo.jpg")
            XCTAssertEqual(opened.mime, "image/jpeg")
            XCTAssertEqual(try Data(contentsOf: opened.url), plain, "size \(size)")
        }
    }

    func testWrongKeyFails() throws {
        let input = temp("note.txt")
        try Data("hello".utf8).write(to: input)
        let sealed = temp("note.coura")
        try CouraContainer.encrypt(password: "right", input: input, name: "note.txt", mime: "text/plain", output: sealed)
        XCTAssertThrowsError(try CouraContainer.decrypt(password: "wrong", input: sealed, outputDir: FileManager.default.temporaryDirectory))
    }

    func testStrongKeyHasEveryKind() {
        let k = CouraContainer.strongKey()
        XCTAssertEqual(k.count, 20)
        XCTAssertTrue(k.contains { $0.isLowercase } && k.contains { $0.isUppercase } && k.contains { $0.isNumber })
    }
}

// A .coura made by the Android app (Files → Encrypt a file, key "InteropKey-2026", on a text file
// "interop.txt"): the iPhone opens it to the same name and bytes.
final class CouraAndroidInteropTests: XCTestCase {
    func testOpensAnAndroidCoura() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "android-interop", withExtension: "coura"))
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let opened = try CouraContainer.decrypt(password: "InteropKey-2026", input: url, outputDir: outDir)
        XCTAssertEqual(opened.name, "interop.txt")
        XCTAssertEqual(String(data: try Data(contentsOf: opened.url), encoding: .utf8), "Hello from Android .coura interop test\n")
    }
}
