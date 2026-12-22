import Foundation
import XCTest
@testable import OKutCore

final class SourceFootageTests: XCTestCase {
    func testOnlyLiteralSourceOrProjectCanBeOpened() throws {
        let document = URL(fileURLWithPath: "/tmp/示例草稿/OKut.json")
        let path = "/tmp/有 空格/原片"
        XCTAssertEqual(try FootageSource.resolve(path, message: "素材来源「\(path)」", document: document),
                       .file(URL(fileURLWithPath: path)))
        XCTAssertThrowsError(try FootageSource.resolve("/tmp", message: "素材来源「\(path)」", document: document))
        XCTAssertThrowsError(try FootageSource.resolve("../其他", message: "使用「../其他」", document: document))
        XCTAssertEqual(try FootageSource.resolve("@project", message: "分析项目文件夹", document: document),
                       .file(document.deletingLastPathComponent()))
        let address = "https://example.com/video.mp4"
        XCTAssertEqual(try FootageSource.resolve(address, message: "读取 " + address, document: document), .remote(URL(string: address)!))
        XCTAssertThrowsError(try FootageSource.resolve(address, message: "读取 " + address + "?variant=1", document: document))
    }

    func testExcerptsOnOneTrackRespectSourceTimeVoiceoverAndAtomicity() throws {
        var base = Draft()
        let canvas = Canvas.standard
        base.setCustomCanvas(canvas)
        let video = Media(url: URL(fileURLWithPath: "/tmp/footage.mov"), start: 8000, duration: 600000,
                          canvas: canvas, hasAudio: true, kind: .video)
        _ = base.append(video)
        let captions = base.addText(at: 0)
        let windows = [FootageWindow(id: "source", start: 1, end: 6, description: "镜头")]
        let cuts = [FootageCut(candidate: 0, sourceSeconds: 2, timelineFrame: 5, durationFrames: 12, includeAudio: false),
                    FootageCut(candidate: 0, sourceSeconds: 4, timelineFrame: 17, durationFrames: 15, includeAudio: false)]
        let result = try base.placingFootage(cuts, windows: windows, media: ["source": video])
        let inserted = try XCTUnwrap(result.tracks.first { !$0.isPrimary && $0.kind == .video && !$0.placements.isEmpty })
        XCTAssertEqual(inserted.placements.map(\.clip.start), [128000,248000])
        XCTAssertEqual(inserted.placements.map(\.position), [10000,34000])
        XCTAssertEqual(result.audioTracks, base.audioTracks)
        XCTAssertEqual(result.tracks.first { $0.isPrimary }, base.tracks.first { $0.isPrimary })
        XCTAssertEqual(result.track(for: captions.id), base.track(for: captions.id))
        let bad = FootageCut(candidate: 0, sourceSeconds: 5.99, timelineFrame: 32, durationFrames: 15, includeAudio: false)
        XCTAssertThrowsError(try base.placingFootage(cuts + [bad], windows: windows, media: ["source":video]))
        XCTAssertEqual(try base.placingFootage([], windows: [], media: [:]).tracks, base.tracks)
    }

    func testRootScanSkipsGeneratedAndNestedDrafts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for file in ["OKut.json","素材/one.MP4","拍摄/two.mov","AI视频/internal.mp4","AI工作区/internal.mp4",
                     "子工程/OKut.json","子工程/other.mov","素材/sound.wav"] {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        let scan = await LibrarySourceFolder.scan([root], contents: .footage)
        XCTAssertEqual(Set(scan.files.map(\.lastPathComponent)), ["one.MP4","two.mov"])
    }
}
