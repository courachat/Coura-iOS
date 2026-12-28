import XCTest
@testable import Coura

// A backup made by COURA for Android becomes this app's backup content (AndroidBackup). The
// fixtures are shaped like Android's file: its zip, manifest and tables (made by a script from
// Android's schema), one plain and one with SQLCipher 4 pages.
final class AndroidBackupTests: XCTestCase {
    private func fixture(_ name: String, _ ext: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: ext))
        return try Data(contentsOf: url)
    }

    func testAndroidTablesBecomeTheBackup() throws {
        let p = try AndroidBackup.payload(zip: try fixture("android-backup-plain", "zip"))
        XCTAssertEqual(p.manifest.account, "TST-AND-ROI")
        XCTAssertEqual(p.manifest.platform, "android")

        let alice = try XCTUnwrap(p.chats.first { $0.id == "PEE-RAB-CDE" })
        XCTAssertEqual(alice.name, "Alice")
        XCTAssertEqual(alice.isPinned, true)
        // The disappearing one stays out.
        XCTAssertEqual(alice.messages.map(\.id), ["m1", "m2", "m3"])
        let m1 = alice.messages[0]
        XCTAssertEqual(m1.text, "Hello from Android")
        XCTAssertFalse(m1.sent)
        XCTAssertEqual(m1.reactions?["TST-AND-ROI"]?.e, "👍")
        XCTAssertEqual(alice.pinnedIds(now: 0), ["m1"])
        let m2 = alice.messages[1]
        XCTAssertTrue(m2.sent)
        XCTAssertEqual(m2.text, "A photo")
        XCTAssertEqual(m2.replyTo, "m1")
        XCTAssertEqual(m2.file?.kind, "image")
        XCTAssertEqual(m2.file?.width, 640)
        let local = try XCTUnwrap(m2.file?.local)
        XCTAssertEqual(p.files[local], Data([1, 2, 3]), "the attachment comes with it")
        XCTAssertEqual(alice.messages[2].trace, true, "a deleted message keeps its trace")

        let team = try XCTUnwrap(p.groups.first)
        XCTAssertEqual(team.name, "Team")
        XCTAssertEqual(team.members.count, 2)
        XCTAssertEqual(team.isMuted, true)
        XCTAssertEqual(team.messages.first?.senderId, "PEE-RAB-CDE")

        XCTAssertEqual(p.callLog.first?.callType, "video")
        XCTAssertEqual(p.callLog.first?.durationSeconds, 42)
        XCTAssertEqual(p.blocked["BAD-GUY-XYZ"], "Spam")
        XCTAssertNotNil(p.prefs["coura.displayName"])
        XCTAssertTrue(p.prefs["coura.pref.readReceipts"]?.contains("true") == true)
        XCTAssertTrue(p.prefs["coura.theme"]?.contains("dark") == true)
    }

    func testSQLCipherPagesDecrypt() throws {
        let entries = try AndroidBackup.Zip.entries(try fixture("android-backup-cipher", "zip"))
        let manifest = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(entries["manifest.json"])) as? [String: Any])
        let key = try XCTUnwrap(manifest["dbKey"] as? String)
        let plain = try AndroidBackup.SQLCipherPages.decrypt(try XCTUnwrap(entries["backup.db"]), keyHex: key)
        XCTAssertEqual(plain, try fixture("android-backup-cipher.expected", "db"))
    }
}
