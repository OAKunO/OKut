import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import OKutCore

final class DraftLibraryTests: XCTestCase {
    func testDirectLaunchResolvesOnlyRegisteredDrafts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = DraftLibrary(supportDirectory: root)
        let numbered = try library.create()
        let project = try library.createProject(at: root.appendingPathComponent("剪辑"))
        let unrelated = root.appendingPathComponent("另一个.json")
        try DraftStore(url: unrelated).save(Draft())
        XCTAssertEqual(try library.registeredURL(for: numbered)?.standardizedFileURL.path, numbered.standardizedFileURL.path)
        XCTAssertEqual(try library.registeredURL(for: project)?.standardizedFileURL.path, project.standardizedFileURL.path)
        XCTAssertNil(try library.registeredURL(for: unrelated))
    }

    func testAdoptedVideoAndLegacyAliasesStayInAILibraryAcrossEdits() throws {
        let folder = URL(fileURLWithPath: "/tmp/draft/AI视频", isDirectory: true)
        func video(_ path: String) -> Media {
            Media(url: URL(fileURLWithPath: path), start: 0, duration: 60_000, canvas: .standard, hasAudio: true)
        }
        let source = video("/tmp/录屏/画面.mp4")
        let ordinary = video("/tmp/other/AI视频/画面.mp4")
        let olderRender = video("/tmp/draft/AI视频/旧版/画面.mp4")
        var draft = Draft()
        let segment = draft.append(source)
        draft.media.append(contentsOf: [ordinary, olderRender, video("/tmp/录屏/画面.mp4")])
        try draft.adoptCodexVideo(segment, title: "开场", prompt: nil)
        XCTAssertEqual(draft.libraryAssets(generatedDirectory: folder).ordinary, [ordinary])
        XCTAssertEqual(draft.libraryAssets(generatedDirectory: folder).aiFiles, [olderRender])
        XCTAssertEqual(draft.aiVideoSegments.map(\.id), [segment])

        // Existing drafts have distinct IDs for the AI placement and the original import.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)) as? [String: Any])
        var media = try XCTUnwrap(json["media"] as? [[String: Any]])
        for index in media.indices { media[index].removeValue(forKey: "aiLibraryRole") }
        json["media"] = media
        var restored = try JSONDecoder().decode(Draft.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(restored.libraryAssets(generatedDirectory: folder).ordinary, [ordinary])
        XCTAssertEqual(restored.aiMedia(for: segment)?.url, source.url)
        XCTAssertEqual(restored.alignedCounterparts(for: [segment]).count, 1)
        restored.removeAIVideoSegment(segment)
        let library = restored.libraryAssets(generatedDirectory: folder)
        XCTAssertEqual(library.ordinary, [ordinary])
        XCTAssertEqual(library.aiFiles.compactMap(\.url), [source.url!, olderRender.url!])
    }

    func testCodexTaskResultsRemainAvailableOnlyInTheAILibraryAfterRegeneration() throws {
        var draft = Draft()
        let segment = draft.addAIVideoSegment()
        try draft.setAIFrameRange(start: 0, end: 9, for: segment)
        let source = try XCTUnwrap(draft.aiMedia(for: segment))
        func output(_ name: String) -> Media {
            Media(url: URL(fileURLWithPath: "/tmp/" + name), start: 0, duration: source.duration,
                  canvas: draft.renderCanvas, hasAudio: false)
        }
        let first = output("first.mp4"), second = output("second.mp4")
        try draft.saveAICodexTaskVideo(first, for: segment, title: nil)
        try draft.saveAICodexTaskVideo(second, for: segment, title: nil)
        draft.media.append(output("first.mp4"))
        let restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertTrue(restored.libraryMedia.isEmpty)
        XCTAssertEqual(restored.libraryAssets().aiFiles.map(\.id), [first.id, second.id])
        XCTAssertEqual(restored.aiCodexTaskOutput(for: segment)?.mediaID, second.id)
        XCTAssertEqual(restored.aiMedia(for: segment)?.id, source.id)
    }

    func testLegacyProjectRecoversTaskResultsByClipReferenceAndProjectFolder() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DraftStore(url: folder.appendingPathComponent("OKut.json"))
        var draft = Draft()
        let segment = draft.addAIVideoSegment()
        try draft.setAIFrameRange(start: 0, end: 9, for: segment)
        let source = try XCTUnwrap(draft.aiMedia(for: segment))
        func video(in directory: URL) -> Media {
            Media(url: directory.appendingPathComponent("结果.mp4"), start: 0, duration: source.duration,
                  canvas: draft.renderCanvas, hasAudio: false)
        }
        let outside = video(in: folder.appendingPathComponent("导入"))
        let previous = video(in: store.generatedMediaDirectory.appendingPathComponent("旧版"))
        let latest = video(in: folder.appendingPathComponent("输出"))
        draft.media.append(contentsOf: [outside, previous])
        try draft.saveAICodexTaskVideo(latest, for: segment, title: nil)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: store.encoded(draft)) as? [String: Any])
        var media = try XCTUnwrap(json["media"] as? [[String: Any]])
        for index in media.indices { media[index].removeValue(forKey: "aiLibraryRole") }
        json["media"] = media
        try JSONSerialization.data(withJSONObject: json).write(to: store.url)

        let reopened = try store.load()
        XCTAssertEqual(reopened.libraryMedia.map(\.id), [outside.id])
        XCTAssertEqual(reopened.libraryAssets().aiFiles.map(\.id), [previous.id, latest.id])
    }

    func testMediaFolderDropCapturesDirectoryTreeOnceAndManualReimportAddsOnlyNewFiles() async throws {
        let fm = FileManager.default
        let root = try temporaryFolder().resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let project = root.appendingPathComponent("草稿", isDirectory: true)
        let source = project.appendingPathComponent("素材", isDirectory: true)
        let camera = source.appendingPathComponent("相机/第一天", isDirectory: true)
        let graphics = source.appendingPathComponent("插图/第一天", isDirectory: true)
        let empty = source.appendingPathComponent("空文件夹", isDirectory: true)
        for folder in [camera, graphics, empty] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let shot = camera.appendingPathComponent("镜头.MOV")
        let image = graphics.appendingPathComponent("封面.png")
        let music = source.appendingPathComponent("配乐.mp3")
        let loose = root.appendingPathComponent("单独导入.mp4")
        for file in [shot, image, music, loose, camera.appendingPathComponent("稿件.txt"), source.appendingPathComponent(".隐藏.mov")] {
            try Data().write(to: file)
        }
        try fm.createSymbolicLink(at: camera.appendingPathComponent("循环"), withDestinationURL: source)
        let scan = await LibrarySourceFolder.scan([camera, source, loose, source, shot], contents: .media)
        XCTAssertEqual(Set(scan.files), [shot, image, music, loose])
        XCTAssertEqual(scan.files.count, 4)
        XCTAssertEqual(scan.directories.count, 6)
        func media(_ url: URL) -> Media {
            Media(url: url, start: 0, duration: 60_000, canvas: .standard, hasAudio: false)
        }
        var draft = Draft()
        draft.media = scan.files.map(media)
        XCTAssertTrue(draft.registerMediaFolders(scan.directories, imported: draft.media))
        XCTAssertFalse(draft.registerMediaFolders(scan.directories, imported: draft.media))
        let store = DraftStore(url: project.appendingPathComponent("OKut.json"))
        try store.save(draft)
        let added = camera.appendingPathComponent("后来拍的.mp4")
        try Data().write(to: added)
        let listing = { (draft: Draft, at: URL?) in
            MediaFolderListing(folders: draft.mediaFolders, at: at, library: draft.libraryMedia, soundEffectIDs: draft.soundEffectIDs)
        }
        var reopened = try store.load()
        XCTAssertEqual(listing(reopened, nil).children.map(\.id), [source])
        XCTAssertEqual(listing(reopened, nil).media.compactMap(\.url), [loose])
        XCTAssertEqual(Set(listing(reopened, source).children.map(\.source.name)), ["相机", "插图", "空文件夹"])
        XCTAssertEqual(listing(reopened, source).media.compactMap(\.url), [music])
        XCTAssertEqual(listing(reopened, camera).media.compactMap(\.url), [shot])
        XCTAssertEqual(listing(reopened, graphics).media.compactMap(\.url), [image])
        XCTAssertEqual(listing(reopened, empty).media.count, 0)
        XCTAssertEqual(listing(reopened, camera).parent?.path, camera.deletingLastPathComponent().path)
        XCTAssertTrue(reopened.soundEffectFolders.isEmpty)

        let second = await LibrarySourceFolder.scan([source], contents: .media)
        let byURL = Dictionary(uniqueKeysWithValues: reopened.media.map { ($0.url!, $0) })
        let assets = second.files.map { byURL[$0] ?? media($0) }
        reopened.media += assets.filter { byURL[$0.url!] == nil }
        XCTAssertTrue(reopened.registerMediaFolders(second.directories, imported: assets))
        XCTAssertEqual(Set(listing(reopened, camera).media.compactMap(\.url)), [shot, added])
        XCTAssertEqual(reopened.mediaFolders.count, draft.mediaFolders.count)
        let nestedAsset = try XCTUnwrap(listing(reopened, camera).media.first)
        _ = reopened.append(nestedAsset)
        XCTAssertEqual(reopened.placements.first?.clip.mediaID, nestedAsset.id)
        try store.save(reopened)

        let moved = root.appendingPathComponent("搬走的草稿", isDirectory: true)
        try fm.moveItem(at: project, to: moved)
        let relocated = try DraftStore(url: moved.appendingPathComponent("OKut.json")).load()
        let movedCamera = moved.appendingPathComponent("素材/相机/第一天", isDirectory: true)
        XCTAssertEqual(Set(listing(relocated, movedCamera).media.map(\.fileName)), ["镜头.MOV", "后来拍的.mp4"])
    }

    func testIndividualMP3JoinsOnlyItsRegisteredParentAndOlderDraftsRecoverWithoutRescanning() async throws {
        let root = try temporaryFolder().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("原素材/配乐", isDirectory: true)
        let other = root.appendingPathComponent("别处/配乐", isDirectory: true)
        for url in [folder, other] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let snapshot = await LibrarySourceFolder.scan([folder.deletingLastPathComponent()], contents: .media)
        var draft = Draft()
        XCTAssertTrue(draft.registerMediaFolders(snapshot.directories, imported: []))

        func audio(_ dir: URL, _ name: String) throws -> Media {
            let url = dir.appendingPathComponent(name)
            try Data().write(to: url)
            return Media(url: url, start: 0, duration: 60_000, canvas: .standard, hasAudio: true, kind: .audio)
        }
        let bgm = try audio(folder, "BGM.mp3")
        let loose = try audio(other, "BGM.mp3")
        let effect = try audio(folder, "音效.mp3")
        _ = try audio(folder, "没有手动导入.mp3")
        let files = try [bgm, loose].map { try XCTUnwrap($0.url) }
        let scan = await LibrarySourceFolder.scan(files, contents: .media)
        XCTAssertEqual(scan.files, files)
        XCTAssertTrue(scan.directories.isEmpty)
        draft.media = [bgm, loose, effect]
        draft.soundEffectIDs = [effect.id]
        let store = DraftStore(url: root.appendingPathComponent("旧草稿.json"))
        try store.save(draft)
        let recovered = try store.load()
        XCTAssertTrue(draft.registerMediaFolders(scan.directories, imported: [bgm, loose]))
        XCTAssertFalse(draft.registerMediaFolders(scan.directories, imported: [bgm, loose]))
        try store.save(draft)
        for version in [recovered, draft, try store.load()] {
            func listing(_ url: URL?) -> [UUID] {
                MediaFolderListing(folders: version.mediaFolders, at: url, library: version.libraryMedia,
                                   soundEffectIDs: version.soundEffectIDs).media.map(\.id)
            }
            XCTAssertEqual(version.mediaFolders.count, 2)
            XCTAssertEqual(listing(folder), [bgm.id])
            XCTAssertEqual(listing(folder.deletingLastPathComponent()), [])
            XCTAssertEqual(listing(nil), [loose.id])
            XCTAssertEqual(version.media.count, 3)
            XCTAssertTrue(version.placements.isEmpty)
        }
    }

    func testMP3InFolderWithEquivalentFileURL() async throws {
        let root = try temporaryFolder().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let scan = await LibrarySourceFolder.scan([root], contents: .media)
        var draft = Draft()
        XCTAssertTrue(draft.registerMediaFolders(scan.directories, imported: []))
        let file = root.appendingPathComponent("子目录/../BGM.mp3")
        let audio = Media(url: file, start: 0, duration: 60_000, canvas: .standard, hasAudio: true, kind: .audio)
        XCTAssertTrue(draft.registerMediaFolders([], imported: [audio]))
        XCTAssertEqual(draft.mediaFolders.first?.mediaIDs, [audio.id])
    }

    func testSoundEffectFoldersScanNestedAudioAndKeepTheirLinksWhenReopened() async throws {
        let root = try temporaryFolder().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("草稿", isDirectory: true)
        let bundled = project.appendingPathComponent("素材", isDirectory: true)
        let external = root.appendingPathComponent("音效包", isDirectory: true)
        let category = external.appendingPathComponent("提示音/短音", isDirectory: true)
        try FileManager.default.createDirectory(at: bundled, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: category, withIntermediateDirectories: true)
        let bell = category.appendingPathComponent("叮.wav")
        let click = bundled.appendingPathComponent("点击.aiff")
        for file in [bell, click, category.appendingPathComponent("说明.txt")] {
            try Data().write(to: file)
        }

        let scan = await LibrarySourceFolder.scan([external, bell, bundled, external], contents: .soundEffects)
        XCTAssertEqual(scan.folders.map(\.url), [external, bundled])
        XCTAssertEqual(Set(scan.files), [bell, click])
        let externalFolder = try XCTUnwrap(scan.folders.first)
        XCTAssertEqual(externalFolder.category(for: bell)?.path, category.path)
        XCTAssertEqual(externalFolder.categoryName(for: category), "音效包 / 提示音 / 短音")
        XCTAssertNil(externalFolder.category(for: click))

        var draft = Draft()
        draft.soundEffectFolders = scan.folders
        let store = DraftStore(url: project.appendingPathComponent("OKut.json"))
        try store.save(draft)
        XCTAssertEqual(try store.load().soundEffectFolders, scan.folders)

        let moved = root.appendingPathComponent("搬走的草稿", isDirectory: true)
        try FileManager.default.moveItem(at: project, to: moved)
        let reopened = try DraftStore(url: moved.appendingPathComponent("OKut.json")).load()
        XCTAssertEqual(reopened.soundEffectFolders.map(\.url), [external, moved.appendingPathComponent("素材", isDirectory: true)])
        let later = category.appendingPathComponent("后来添加.mp3")
        try Data().write(to: later)
        let refreshed = await LibrarySourceFolder.scan(reopened.soundEffectFolders.map(\.url), contents: .soundEffects, includeIndividualFiles: false)
        XCTAssertEqual(Set(refreshed.files), [bell, later, moved.appendingPathComponent("素材/点击.aiff")])
    }

    func testRemovingMissingMediaFromLibraryPreservesExistingTimelineClips() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.mov")
        let unusedURL = folder.appendingPathComponent("unused.wav")
        try Data("test source".utf8).write(to: source)
        XCTAssertTrue(Media.isReadableSource(source))
        XCTAssertFalse(Media.isReadableSource(folder))

        let used = Media(url: source, start: 0, duration: 60_000, canvas: .standard, hasAudio: true)
        let unused = Media(url: unusedURL, start: 0, duration: 60_000, canvas: .standard, hasAudio: true, kind: .audio)
        var draft = Draft()
        draft.append(used)
        draft.media.append(unused)
        let placements = draft.placements
        XCTAssertEqual(placements.count, 2)
        XCTAssertEqual(draft.libraryMedia, [used, unused])

        try FileManager.default.removeItem(at: source)
        XCTAssertFalse(Media.isReadableSource(source))
        XCTAssertTrue(draft.removeFromLibrary(used.id))
        XCTAssertTrue(draft.removeFromLibrary(unused.id))
        XCTAssertFalse(draft.removeFromLibrary(used.id))
        XCTAssertTrue(draft.libraryMedia.isEmpty)
        XCTAssertEqual(draft.media, [used])
        XCTAssertEqual(draft.placements, placements)

        let store = DraftStore(url: folder.appendingPathComponent("Draft.json"))
        try store.save(draft)
        var reopened = try store.load()
        XCTAssertTrue(reopened.libraryMedia.isEmpty)
        XCTAssertEqual(reopened.placements, placements)
        try Data("restored original".utf8).write(to: source)
        XCTAssertTrue(Media.isReadableSource(source))
        XCTAssertTrue(reopened.restoreToLibrary([used.id]))
        XCTAssertEqual(reopened.libraryMedia, [used])
        XCTAssertEqual(reopened.placements, placements)
    }

    func testMediaFolderIsTheDraftNameAndOnlyNewDirectoriesBecomeProjects() throws {
        let root = try temporaryFolder().resolvingSymlinksInPath()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let library = DraftLibrary(supportDirectory: root.appendingPathComponent("support"))
        let source = root.appendingPathComponent("示例-创意工作台", isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let first = try library.createProject(in: source)
        XCTAssertEqual(first.deletingLastPathComponent().deletingLastPathComponent(), source)
        XCTAssertEqual(try library.load(first).name, source.lastPathComponent)
        let occupied = source.appendingPathComponent("示例-创意工作台 2")
        try Data([42]).write(to: occupied)
        let next = try library.createProject(in: source)
        XCTAssertEqual(try library.load(next).name, "示例-创意工作台 3")
        XCTAssertEqual(try Data(contentsOf: occupied), Data([42]))
        XCTAssertFalse(DraftStore.isProjectDirectory(source))
        XCTAssertThrowsError(try library.createProject(in: first.deletingLastPathComponent()))
        XCTAssertEqual(Set(try library.entries().map(\.url)), [first, next])
    }

    func testFolderImportSkipsNestedDraftsAndRepairsOldFolderSnapshots() async throws {
        let root = try temporaryFolder().resolvingSymlinksInPath()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let package = root.appendingPathComponent("未命名草稿 4", isDirectory: true)
        let workspace = package.appendingPathComponent("剪辑参考", isDirectory: true)
        let camera = root.appendingPathComponent("AI视频", isDirectory: true)
        for folder in [workspace, camera] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let source = camera.appendingPathComponent("素材.mp4")
        let example = workspace.appendingPathComponent("示例.mov")
        for file in [source, example] { try Data().write(to: file) }
        // Capture exactly the snapshot produced by the old marker-unaware scanner.
        let legacy = await LibrarySourceFolder.scan([root], contents: .media)
        var draft = Draft()
        draft.media = legacy.files.map { Media(url: $0, start: 0, duration: 60_000, canvas: .standard, hasAudio: false) }
        XCTAssertTrue(draft.registerMediaFolders(legacy.directories, imported: draft.media))
        _ = draft.append(try XCTUnwrap(draft.media.first { $0.url == example }))
        let tracks = draft.tracks
        try DraftStore(url: package.appendingPathComponent("OKut.json")).save(Draft())
        let scan = await LibrarySourceFolder.scan([root, package, root], contents: .media)
        XCTAssertEqual(scan.files, [source])
        XCTAssertEqual(Set(scan.directories.map(\.url)), [root, camera])
        XCTAssertEqual(scan.folders.map(\.url), [root])
        XCTAssertTrue(draft.discardNestedProjectImports())
        XCTAssertFalse(draft.discardNestedProjectImports())
        XCTAssertEqual(Set(draft.mediaFolders.map(\.id)), [root, camera])
        XCTAssertEqual(draft.libraryMedia.compactMap(\.url), [source])
        XCTAssertEqual(draft.tracks, tracks)
        XCTAssertEqual(draft.media.count, 2)
    }

    func testProjectMoveKeepsOriginalMediaPathsAndRelocatesGeneratedVideo() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = DraftLibrary(supportDirectory: root.appendingPathComponent("support"))
        let path = root.appendingPathComponent("自定义位置/第一期", isDirectory: true)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let url = try library.createProject(at: path)
        let store = DraftStore(url: url)
        let canonicalPath = path.resolvingSymlinksInPath()
        XCTAssertEqual(url.lastPathComponent, "OKut.json")
        XCTAssertEqual(try library.load(url).name, "第一期")
        XCTAssertEqual(try library.entries().map(\.url), [url])
        XCTAssertEqual(library.creationDirectory.resolvingSymlinksInPath(), canonicalPath.deletingLastPathComponent())
        XCTAssertThrowsError(try library.createProject(at: path))
        let guidance = DraftGuidance(document: url)
        let readme = try XCTUnwrap(guidance.readme)
        let handbook = try XCTUnwrap(guidance.handbook)
        XCTAssertEqual(readme, canonicalPath.appendingPathComponent("README.md"))
        XCTAssertEqual(handbook, canonicalPath.appendingPathComponent("剪辑参考/AI剪辑参考手册.md"))
        XCTAssertTrue(try String(contentsOf: readme, encoding: .utf8).contains("剪辑参考/AI剪辑参考手册.md"))
        XCTAssertTrue(try String(contentsOf: handbook, encoding: .utf8).contains("create_ai_segment"))
        for skill in DraftGuidance.Skill.allCases {
            XCTAssertEqual(guidance.skill(skill), canonicalPath.appendingPathComponent("剪辑参考/\(skill.rawValue)/SKILL.md"))
        }
        let sfx = canonicalPath.appendingPathComponent("剪辑参考/procedural-sfx")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sfx.appendingPathComponent("scripts/procedural_sfx.py").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sfx.appendingPathComponent("LICENSE").path))

        let source = try makeImage(in: root.appendingPathComponent("原素材"))
        let original = try Data(contentsOf: source)
        var draft = try library.load(url)
        let clipID = draft.append(try await MediaEngine.inspect(source))
        let resultURL = store.generatedMediaDirectory.appendingPathComponent("output.mp4")
        let resultBytes = Data("mock generated file".utf8)
        try resultBytes.write(to: resultURL)
        let segment = draft.addAIVideoSegment()
        try draft.setAIFrame(0, at: .start, for: segment)
        try draft.setAIFrame(0, at: .end, for: segment)
        _ = try draft.installAIVideo(Media(url: resultURL, start: 0, duration: draft.renderCanvas.frameTicks,
                                          canvas: draft.renderCanvas, hasAudio: false), for: segment, mode: .picture)
        try store.save(draft)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: canonicalPath.path)),
                       ["OKut.json", "AI视频", "README.md", "剪辑参考"])
        XCTAssertEqual(try store.load().media.first?.url, source)

        let otherDraftURL = try library.createProject(at: root.appendingPathComponent("第二期"))
        XCTAssertNotEqual(DraftGuidance(document: otherDraftURL).readme, guidance.readme)
        var other = try library.load(otherDraftURL)
        let clipboard = try XCTUnwrap(draft.copyClips([clipID]))
        XCTAssertEqual(other.paste(clipboard, at: 0).count, 1)
        XCTAssertEqual(other.media.first?.url, source)

        let moved = root.appendingPathComponent("搬走后的文件夹", isDirectory: true)
        let customizedReadme = Data("# 本草稿的剪辑说明\n".utf8)
        try customizedReadme.write(to: readme)
        try FileManager.default.moveItem(at: path, to: moved)
        let reopened = try library.registerProject(in: moved)
        let newGuidance = DraftGuidance(document: reopened)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(newGuidance.readme)), customizedReadme)
        XCTAssertEqual(newGuidance.handbook?.path, moved.resolvingSymlinksInPath().appendingPathComponent("剪辑参考/AI剪辑参考手册.md").path)
        let movedDraft = try library.load(reopened)
        XCTAssertEqual(movedDraft.media.first?.url, source)
        XCTAssertEqual(try Data(contentsOf: source), original)
        let relocated = try XCTUnwrap(movedDraft.aiMedia(for: segment)?.url)
        XCTAssertEqual(relocated.path, moved.resolvingSymlinksInPath().appendingPathComponent("AI视频/output.mp4").path)
        XCTAssertEqual(try Data(contentsOf: relocated), resultBytes)
        XCTAssertEqual(Set(try library.entries().map(\.url)), [reopened, otherDraftURL])
    }

    func testProjectRejectsMediaPathsThatEscapeItsFolder() {
        let base = URL(fileURLWithPath: "/tmp/test-okut", isDirectory: true)
        XCTAssertNil(DraftStore.projectFile(at: "素材/../../source.mov", in: base))
        XCTAssertNil(DraftStore.projectFile(at: "/素材/source.mov", in: base))
        XCTAssertEqual(DraftStore.projectFile(at: "AI视频/output.mp4", in: base)?.path, "/tmp/test-okut/AI视频/output.mp4")
        XCTAssertEqual(DraftStore.projectFile(at: "素材/旧素材.mov", in: base)?.path, "/tmp/test-okut/素材/旧素材.mov")
    }

    func testLegacyAndNewDraftsSaveIndependently() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let legacyURL = folder.appendingPathComponent("Draft.json")
        var legacy = Draft()
        legacy.name = "已有剪辑"
        let mediaURL = folder.appendingPathComponent("source.mov")
        let media = Media(url: mediaURL, start: 4_000, duration: 60_000, canvas: .standard, hasAudio: true)
        legacy.append(media)
        try DraftStore(url: legacyURL).save(legacy)
        let original = try Data(contentsOf: legacyURL)

        let library = DraftLibrary(supportDirectory: folder)
        let first = try library.create()
        let second = try library.create()
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try library.load(second).name, "未命名草稿 2")
        var edited = try library.load(first)
        XCTAssertTrue(edited.media.isEmpty)
        edited.name = "新剪辑"
        try DraftStore(url: first).save(edited)

        let restored = DraftLibrary(supportDirectory: folder)
        let entries = try restored.entries()
        XCTAssertEqual(Set(entries.map(\.name)), ["已有剪辑", "新剪辑", "未命名草稿 2"])
        let legacyEntry = try XCTUnwrap(entries.first { $0.url == legacyURL })
        XCTAssertEqual(legacyEntry.duration, 60_000)
        XCTAssertEqual(legacyEntry.cover?.media.url, mediaURL)
        XCTAssertEqual(legacyEntry.cover?.time, 24_000)
        XCTAssertEqual(try restored.load(legacyURL).clips, legacy.clips)
        XCTAssertEqual(try Data(contentsOf: legacyURL), original)
    }

    func testDamagedEntryDoesNotHideOtherDraftsOrTurnIntoABlankDraft() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = DraftLibrary(supportDirectory: folder)
        XCTAssertTrue(try library.entries().isEmpty)
        let damaged = try library.create()
        let other = try library.create()
        try Data("broken".utf8).write(to: damaged)
        let date = Date(timeIntervalSince1970: 100)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: other.path)
        try Data().write(to: other.deletingLastPathComponent().appendingPathComponent("README.json"))

        let entries = try library.entries()
        XCTAssertEqual(entries.map { $0.url.lastPathComponent }, [damaged.lastPathComponent, other.lastPathComponent])
        XCTAssertNil(entries.first?.duration)
        XCTAssertThrowsError(try library.load(damaged))
        XCTAssertThrowsError(try library.load(folder.appendingPathComponent("missing.json")))
        XCTAssertEqual(try Data(contentsOf: damaged), Data("broken".utf8))
    }

    func testRenameChangesOnlyTheTitleForLegacyAndNumberedDrafts() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = DraftLibrary(supportDirectory: folder)
        let legacy = folder.appendingPathComponent("Draft.json")
        try DraftStore(url: legacy).save(Draft())
        let numbered = try library.create()
        for url in [legacy, numbered] {
            let before = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            var expected = before
            expected["futureField"] = ["preserve": true]
            let contents = try JSONSerialization.data(withJSONObject: expected)
            try contents.write(to: url)
            let entry = try XCTUnwrap(library.entries().first { $0.url.lastPathComponent == url.lastPathComponent })
            XCTAssertThrowsError(try library.rename(entry, to: " \n "))
            XCTAssertEqual(try Data(contentsOf: url), contents)
            try library.rename(entry, to: "  新标题 / 剪辑  ")
            expected["name"] = "新标题 / 剪辑"
            let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary)
            XCTAssertEqual(saved, expected as NSDictionary)
            XCTAssertEqual(try library.load(url).name, "新标题 / 剪辑")
        }
        XCTAssertEqual(try library.entries().count, 2)
    }

    func testAnotherLibraryCannotTrashADraftAndMissingDraftIsNotRecreated() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = DraftLibrary(supportDirectory: folder)
        let other = DraftLibrary(supportDirectory: folder.appendingPathComponent("other"))
        let url = try library.create()
        let entry = try XCTUnwrap(library.entries().first)
        XCTAssertThrowsError(try other.moveToTrash(entry))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try library.rename(entry, to: "改名"))
        XCTAssertThrowsError(try library.moveToTrash(entry))
        XCTAssertTrue(try library.entries().isEmpty)
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("OKutLibraryTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func makeImage(in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("图片.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }
}
