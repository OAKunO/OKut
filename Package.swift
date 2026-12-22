// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "OKut",
    platforms: [.macOS("15.0")],
    products: [.executable(name: "OKut", targets: ["OKut"])],
    targets: [
        .target(name: "OKutCore", resources: [.copy("Resources/TimelineTiming.mov"), .copy("Resources/speech_selection_mcp.py"), .copy("Resources/make_ai_video.py"), .copy("Resources/video_sound.py"), .copy("Resources/procedural_sfx.py"), .copy("Resources/model_gateway.py"), .copy("Resources/live_codex.py"), .copy("Resources/stream_usage.py"), .copy("Resources/project_context.py"), .copy("Resources/video_chat.py"), .copy("Resources/footage.py")]),
        .executableTarget(name: "OKut", dependencies: ["OKutCore"],
                          resources: [.copy("Resources/recognize_speech.py"), .copy("Resources/okut_mcp.py"),
                                      .copy("Resources/codex_recording.py")]),
        .testTarget(name: "OKutCoreTests", dependencies: ["OKutCore"])
    ]
)
