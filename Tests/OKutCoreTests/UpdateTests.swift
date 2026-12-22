import Foundation
import XCTest
@testable import OKutCore

final class UpdateTests: XCTestCase {
    private var manifest: [String: Any] {
        ["version": "0.11.0", "build": 207, "minimumSystemVersion": "15.0",
         "download": "https://github.com/OAKunO/OKut/releases/download/v0.11.0/OKut-0.11.0-macOS-Universal.dmg",
         "bytes": 3, "sha256": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
         "notes": ["软件更新"]]
    }

    private func release(_ overrides: [String: Any] = [:]) throws -> UpdateRelease {
        let data = try JSONSerialization.data(withJSONObject: ["windows": [:], "macos": manifest.merging(overrides) { _, rhs in rhs }])
        return try UpdateRelease.parse(data)
    }

    func testUpgradeRequiresNewBuildAndCompatibleVersion() throws {
        let r = try release()
        XCTAssertTrue(r.isNewer(than: "0.10.137", build: 206))
        XCTAssertTrue(r.isNewer(than: "0.9.0", build: 203))
        XCTAssertFalse(r.isNewer(than: "0.11.0", build: 207))
        XCTAssertFalse(r.isNewer(than: "0.12.0", build: 206))
        XCTAssertFalse(r.isNewer(than: "0.10.0", build: 209))
        XCTAssertFalse(r.supports(.init(majorVersion: 14, minorVersion: 9, patchVersion: 1)))
        XCTAssertTrue(r.supports(.init(majorVersion: 15, minorVersion: 0, patchVersion: 0)))
    }

    func testBadCatalogAndExternalURLsRejected() throws {
        for url in ["file:///tmp/a.dmg", "http://github.com/OAKunO/OKut", "https://github.com.evil.invalid/",
                    "https://github.com/OAKunO/OKut/releases/download/v0.10.0/OKut-0.11.0-macOS-Universal.dmg"] {
            XCTAssertThrowsError(try release(["download": url]))
        }
        XCTAssertThrowsError(try release(["version": "../fake"]))
        XCTAssertThrowsError(try release(["sha256": "unknown"]))
        XCTAssertThrowsError(try release(["bytes": 0]))
        XCTAssertThrowsError(try UpdateRelease.parse(Data(repeating: 32, count: 65_537)))
        XCTAssertNoThrow(try release(["download": "https://oakuno.com/downloads/okut/OKut-0.11.0-macOS-Universal.dmg"]))
    }

    func testBackoffAndClockChange() {
        let now = Date()
        XCTAssertEqual(UpdateRelease.nextCheck(success: nil, attempt: nil, now: now), 0)
        XCTAssertEqual(UpdateRelease.nextCheck(success: now, attempt: nil, now: now), 86400)
        XCTAssertEqual(UpdateRelease.nextCheck(success: nil, attempt: now, now: now), 3600)
        XCTAssertEqual(UpdateRelease.nextCheck(success: now, attempt: now, now: now.addingTimeInterval(86400)), 0)
        XCTAssertEqual(UpdateRelease.nextCheck(success: now.addingTimeInterval(10), attempt: nil, now: now), 0)
    }

    func testCorruptionAndUnsignedUpdateRejected() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let r = try release()
        try Data("abc".utf8).write(to: url)
        try r.verifyFile(url)
        XCTAssertThrowsError(try r.stage(dmg: url, beside: url))
        for value in ["abd", "ab", "abcx"] {
            try Data(value.utf8).write(to: url)
            XCTAssertThrowsError(try r.verifyFile(url))
        }
    }

    func testAtomicReplacementAndRollback() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let installed = dir.appendingPathComponent("old"), staged = dir.appendingPathComponent("new")
        try Data("old".utf8).write(to: installed)
        try Data("new".utf8).write(to: staged)
        XCTAssertThrowsError(try UpdateRelease.exchange(installed, staged) { throw UpdateError.launch })
        XCTAssertEqual(try String(contentsOf: installed), "old")
        XCTAssertEqual(try String(contentsOf: staged), "new")
        try UpdateRelease.exchange(installed, staged) {}
        XCTAssertEqual(try String(contentsOf: installed), "new")
        XCTAssertEqual(try String(contentsOf: staged), "old")
    }
}
