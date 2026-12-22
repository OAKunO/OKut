#!/usr/bin/env python3
"""Exercise the draft editor with a disposable copy of a synthetic 500-caption project."""
import argparse
import json
import os
import plistlib
import shutil
import subprocess
import tempfile
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "演示" / "时间线手势"
BUILD = ROOT / ".build" / "timeline-replay"


def run(args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def build_app(folder):
    env = dict(os.environ, CLANG_MODULE_CACHE_PATH=str(ROOT / ".build" / "ModuleCache"))
    build = ["swift", "build", "--disable-sandbox", "--manifest-cache", "local",
             "-c", "release", "--scratch-path", str(BUILD)]
    run([*build, "-Xswiftc", "-DZOOM_QA", "-debug-info-format", "none", "--product", "OKut"], cwd=ROOT, env=env)
    binaries = Path(subprocess.check_output([*build, "--show-bin-path"], cwd=ROOT, env=env, text=True).strip())
    app = folder / "OKut 时间线回归.app"
    contents = app / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    (contents / "Resources").mkdir()
    shutil.copy2(binaries / "OKut", contents / "MacOS" / "OKut")
    for bundle in ["OKut_OKutCore.bundle", "OKut_OKut.bundle"]:
        shutil.copytree(binaries / bundle, contents / "Resources" / bundle)
    info = plistlib.loads((ROOT / "Resources/Info.plist").read_bytes())
    info.pop("CFBundleIconFile", None)
    info.update(CFBundleIdentifier="com.oakuno.okut.replay." + uuid.uuid4().hex,
                CFBundleName=app.stem, CFBundleDisplayName=app.stem)
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    run(["codesign", "--force", "--sign", "-", str(app)])
    return app


def add_cut_tracks(draft):
    """Four video/audio pairs with matching 4-second cuts, plus the original caption lane."""
    base = draft["tracks"][-1]
    video_source = base["placements"][0]["clip"]
    audio_source = draft["audioTracks"][0]["placements"][0]["clip"]
    draft["tracks"] = draft["tracks"][:-1]
    draft["audioTracks"] = []

    def stable_id(name):
        return str(uuid.uuid5(uuid.NAMESPACE_URL, "okut-timeline-test/" + name))

    for layer in range(4):
        track_id = stable_id(f"video/{layer}")
        videos, audio = [], []
        for index in range(250):
            start = index * 240_000
            link = stable_id(f"pair/{layer}/{index}")
            for kind, source, placements in [("video", video_source, videos), ("audio", audio_source, audio)]:
                clip = dict(source, id=stable_id(f"{kind}/{layer}/{index}"), audioVideoLink=link,
                            start=start, duration=240_000)
                placements.append({"position": start, "clip": clip})
        draft["tracks"].append({"id": track_id, "isPrimary": layer == 3, "placements": videos})
        draft["audioTracks"].append({"id": stable_id(f"audio/{layer}"), "isPrimary": False,
                                     "sourceVideoTrackID": track_id, "placements": audio})

    primary_audio = draft["audioTracks"][-1]["placements"]
    for track in draft["tracks"]:
        if track.get("isTextTrack"):
            for item in track["placements"]:
                timing = item["clip"]["textStyle"]["captionTiming"]
                timing["audioClipID"] = primary_audio[item["position"] // 240_000]["clip"]["id"]


def synthetic_draft(captions):
    def uid():
        return str(uuid.uuid4())
    media, video, audio, base = uid(), uid(), uid(), uid()
    canvas = dict(width=640, height=360, frameTicks=2000)
    def placement(identifier):
        return dict(position=0, clip=dict(id=identifier, mediaID=media, start=0,
                                         duration=60_000_000, audioVideoLink=video))
    tracks = [dict(id=base, isPrimary=True, placements=[placement(video)])]
    if captions:
        items = []
        for index in range(captions):
            position = 120_000 * index
            text = f"测试字幕{index:03d}"
            units = [dict(characterOffset=i, start=i*10000, end=(i+1)*10000,
                          sourceStart=position+i*10000, sourceEnd=position+(i+1)*10000)
                     for i in range(len(text))]
            timing = dict(text=text, audioMediaID=media, audioClipID=audio, estimated=True, units=units)
            style = dict(content=text, fontFamily="", fontSize=32, shadow=True, captionTiming=timing)
            items.append(dict(position=position, clip=dict(id=uid(), mediaID=uid(), start=0,
                                                          duration=110_000, textStyle=style)))
        tracks.insert(0, dict(id=uid(), isPrimary=False, isTextTrack=True, placements=items))
    return dict(name="时间线回归", canvas=canvas, customCanvas=canvas, hasAudioVideoLinks=True,
                media=[dict(id=media, start=0, duration=60_000_000, canvas=canvas, hasAudio=True)],
                tracks=tracks, audioTracks=[dict(id=uid(), isPrimary=False, sourceVideoTrackID=base,
                                                placements=[placement(audio)])])


def replay(app, folder, label, flags, captions=500, many_tracks=False):
    fixture = FIXTURE / ("Draft.json" if captions else "无字幕对照.json")
    draft = json.loads(fixture.read_bytes()) if fixture.is_file() else synthetic_draft(captions)
    draft["media"][0]["url"] = (folder / "山间.mp4").as_uri()
    if many_tracks:
        add_cut_tracks(draft)
    project = folder / "Draft.json"
    project.write_text(json.dumps(draft, ensure_ascii=False))
    result = folder / (label + ".json")
    args = ["--zoom-report", str(result), *flags]
    try:
        run(["open", "-n", "-W", "--env", f"OKUT_DRAFT_PATH={project}", str(app), "--args", *args], timeout=45)
    except subprocess.TimeoutExpired:
        raise RuntimeError(f"{label} 没有在规定时间内生成回放报告") from None
    report = json.loads(result.read_bytes())
    assert report["captions"] == captions, label
    if "--check-appearance" in flags:
        from PIL import Image, ImageChops
        with Image.open(result.with_suffix(".moving.png")) as a, Image.open(result.with_suffix(".idle.png")) as b:
            moving, idle = a.convert("RGB"), b.convert("RGB")
            assert len(moving.getcolors(moving.width * moving.height)) > 32, f"{label} 轨道截图缺少内容"
            assert moving.size == idle.size and ImageChops.difference(moving, idle).getbbox() is None, f"{label} 滑动与静止画面不同"
            print(f"{label} 滑动与静止画面逐像素一致", flush=True)
    if "--pan-replay" in flags:
        assert report["rulerSeekErrorTicks"] == 0 and report["expectedFinal"] > 0 and abs(report["final"] - report["expectedFinal"]) <= 1, label
        assert abs(report["final"] - report["logical"]) < 1 and report["motionMS"], label
    elif "--pinch-replay" in flags:
        assert report["events"] == report["received"] and report["pinchStarts"] == 1 and report["settled"], label
        assert abs(report["finalZoom"] - report["expectedFinalZoom"]) < 1e-7, label
        assert report["finalAnchorErrorPT"] < 1 and abs(report["panDistance"] - 90) < 1, label
    else:
        assert len(report["observedZoom"]) == 4 * report["stepsPerLeg"], label
        assert min(report["observedZoom"]) < max(report["observedZoom"]), label
    if "--playing" in flags:
        assert report.get("playing") or report.get("playingFrames", 0) > 0, label
    if "--fast" in flags:
        assert report["events"] == (55 if "--sparse" in flags else 960), label
    if "--check-target" in flags:
        if not report["clipHit"] and not report.get("keyWindow", True):
            raise RuntimeError(f"{label} 手势回放已结束，测试窗口没有焦点，未能验证鼠标点选")
        assert report["clipHit"], f"{label} 手势结束后点选了错误的片段"
    if many_tracks:
        intervals = sorted(report.get("frameMS", report.get("intervalMS", [])))
        assert len(intervals) > 10, f"{label} 手势期间没有持续刷新"
        print(f"{label} 帧间隔 P95 {intervals[int(.95 * (len(intervals) - 1))]:.2f} ms", flush=True)
    print(label + " 通过", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--many-tracks", action="store_true", help="测试含 2500 个片段的 9 轨时间线")
    options = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="okut-timeline-replay-", dir="/private/tmp") as tmp:
        folder = Path(tmp)
        if (FIXTURE / "山间.mp4").is_file():
            shutil.copy2(FIXTURE / "山间.mp4", folder / "山间.mp4")
        else:
            run(["ffmpeg", "-v", "error", "-stream_loop", "-1", "-i", str(ROOT / "Tests/Fixtures/timing.mp4"),
                 "-t", "1000", "-c", "copy", str(folder / "山间.mp4")])
        app = build_app(folder)
        if options.many_tracks:
            for audio, lane in [(False, "视频轨"), (True, "音轨")]:
                for sparse, rate in [(False, "连续"), (True, "间歇")]:
                    flags = ["--fast", "--check-target"]
                    if audio:
                        flags.append("--audio-lanes")
                    if sparse:
                        flags.append("--sparse")
                    appearance = [] if sparse else ["--check-appearance"]
                    replay(app, folder, lane + rate + "平移", ["--pan-replay", *flags, *appearance], many_tracks=True)
                    replay(app, folder, lane + rate + "捏合", ["--pinch-replay", "--release-zoomed",
                           "--handoff", *flags], many_tracks=True)
            replay(app, folder, "上下移动轨道", ["--pan-replay", "--vertical", "--fast", "--check-target"], many_tracks=True)
            raise SystemExit(0)
        replay(app, folder, "滑条与捏合", [])
        replay(app, folder, "无字幕对照", [], captions=0)
        replay(app, folder, "快速平移", ["--pan-replay", "--fast", "--sparse"])
        replay(app, folder, "播放中标尺平移", ["--pan-replay", "--fast", "--header", "--playing"])
        replay(app, folder, "捏合转平移", ["--pinch-replay", "--fast", "--sparse", "--release-zoomed", "--handoff"])
        replay(app, folder, "全览平移", ["--pan-replay", "--overview", "--fast", "--sparse"])
        replay(app, folder, "快速连续捏合", ["--pinch-replay", "--fast", "--release-zoomed", "--handoff"])
        replay(app, folder, "播放中捏合", ["--pinch-replay", "--fast", "--sparse", "--release-zoomed", "--playing"])
