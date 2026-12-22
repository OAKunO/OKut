"""OKut's per-segment Codex job. The working directory contains only scoped inputs."""
import asyncio
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
from fractions import Fraction
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from model_gateway import codex_binary, report_chat_usage, request_model
from project_context import local_edit, manuscript_excerpt
from video_sound import CUE_INSTRUCTIONS, finish_sound


def executable(name):
    for directory in ("/opt/homebrew/bin", "/usr/local/bin"):
        candidate = Path(directory, name)
        if os.access(candidate, os.X_OK):
            return str(candidate)
    found = shutil.which(name)
    if not found:
        raise ValueError("制作视频需要本机的 FFmpeg 和 ffprobe。")
    return found


def validate(path, brief, probe):
    if path.is_symlink() or not path.is_file():
        raise ValueError("Codex 没有产出可用的 result.mp4。")
    info = subprocess.check_output([probe, "-v", "error", "-select_streams", "v:0", "-show_entries",
                                    "stream=width,height,time_base,duration_ts,avg_frame_rate,nb_frames,start_pts:format=format_name",
                                    "-of", "json", str(path)], timeout=60)
    metadata = json.loads(info)
    if brief["mode"] == "codexTask" and "mp4" not in metadata.get("format", {}).get("format_name", "").split(","):
        raise ValueError("Codex 的交付文件不是可用的 MP4。")
    streams = metadata["streams"]
    if not streams:
        raise ValueError("生成文件缺少视频轨。")
    stream = streams[0]
    rate = Fraction(brief["ticksPerSecond"], brief["frameTicks"])
    count = brief["endFrameInclusive"] - brief["startFrame"] + 1
    if ((stream["width"], stream["height"]) != (brief["width"], brief["height"])
            or int(stream.get("start_pts", -1)) != 0 or int(stream.get("nb_frames", 0)) != count
            or Fraction(stream["avg_frame_rate"]) != rate
            or int(stream["duration_ts"]) * Fraction(stream["time_base"]) != count / rate):
        raise ValueError("生成结果的尺寸、帧数或帧率不符合草稿设置。请重试。")
    times = subprocess.check_output([probe, "-v", "error", "-select_streams", "v:0", "-show_packets",
                                     "-show_entries", "packet=pts", "-of", "csv=p=0", str(path)], timeout=120)
    stamps = sorted(int(line) for line in times.splitlines() if line.strip())
    step = 1 / (Fraction(stream["time_base"]) * rate)
    if len(stamps) != count or any(pts != i * step for i, pts in enumerate(stamps)):
        raise ValueError("生成视频的实际帧间隔不符合草稿帧率，请重新生成。")


def call_codex(directory, prompt, env, *, images=(), reply=None, schema=None, task="video", chat=False):
    if (directory / "brand-identity.md").is_file():
        prompt += "\n本镜首次介绍软件、平台或品牌时，请读取任务目录的 brand-identity.md。先单独展示真实大图标，再让同一图标缩小移到角落，落稳后才展示内容。需要留存制作源码时，将用到的标识内嵌到 scene.py，保证可以独立重渲染。"
    asyncio.run(request_model(task, prompt, directory, env=env,
                              images=images, reply=reply, schema=schema, on_event=report_chat_usage if chat else None))


def reference_images(directory, frames, rate, ffmpeg):
    pictures = []
    for i, frame in enumerate(sorted({0, (frames - 1) // 2, frames - 1})):
        path = directory / f"reference-{i}.jpg"
        subprocess.run([ffmpeg, "-nostdin", "-loglevel", "error", "-ss", f"{float(frame / rate):.9f}",
                        "-i", str(directory / "reference.mp4"), "-frames:v", "1", "-vf",
                        "scale=768:768:force_original_aspect_ratio=decrease", "-y", str(path)],
                       check=True, timeout=180)
        if path.is_file():
            pictures.append(path)
    return pictures


def read_reference(job, frames, rate, ffmpeg, env):
    # The Swift caller supplies a temporary range export. Only textual observations
    # cross from this disposable reference session to the empty drawing workspace.
    with tempfile.TemporaryDirectory(prefix="OKut-reference-") as scratch:
        directory = Path(scratch)
        shutil.move(str(job / "reference.mp4"), directory / "reference.mp4")
        shutil.copyfile(job / "brief.json", directory / "brief.json")
        images = reference_images(directory, frames, rate, ffmpeg)
        notes = directory / "notes.txt"
        call_codex(directory, """为后续的原创视频绘制观察本段口播。阅读 brief.json 的提示词、参考稿和逐字时间，
结合 reference.mp4 的实际内容与附图，简述这一段讲什么、哪些词或动作值得在什么时刻用新画面表现。
时间以片段开头为零。只回复有依据的文字观察，用普通文本表达，省略文件位置、媒体数据和制作命令。""",
                   env, images=images, reply=notes, chat=(job / "chat-request.txt").is_file())
        observations = notes.read_text().strip() if notes.is_file() else ""
        if not observations:
            raise ValueError("Codex 未能读出参考内容，请重试。")
        return observations


def check_codex_task():
    paths, blockers = {}, []
    for tool, locate in (("codex", codex_binary), ("ffmpeg", lambda: executable("ffmpeg")),
                         ("ffprobe", lambda: executable("ffprobe"))):
        try:
            paths[tool] = locate()
        except ValueError:
            blockers.append(tool + "Missing")
    return {"ready": not blockers, "scope": "localDependencies", "executables": paths, "blockers": blockers,
            "sandbox": "workspace-write", "screenRecording": "notChecked", "accessibility": "notChecked"}


class CodexTaskBlocked(ValueError):
    pass


def run_codex_video_task(job, brief):
    preflight = check_codex_task()
    if not preflight["ready"]:
        raise CodexTaskBlocked("本机依赖不可用（" + "、".join(preflight["blockers"]) + "）。")
    tools = preflight["executables"]
    frames = brief["endFrameInclusive"] - brief["startFrame"] + 1
    rate = Fraction(brief["ticksPerSecond"], brief["frameTicks"])
    schema, report = job / "result-schema.json", job / "result-report.json"
    schema.write_text(json.dumps({
        "type": "object", "additionalProperties": False, "required": ["status", "title", "reason"],
        "properties": {"status": {"type": "string", "enum": ["completed", "blocked", "failed"]},
                       "title": {"type": "string"}, "reason": {"type": "string"}},
    }), encoding="utf-8")
    prompt = f"""执行下方用户的视频任务。你负责使用当前会话中获准的工具完成操作和成片，遵守用户给出的范围及限制。
这条任务不使用 Codex Computer Use。若用户要求真实画面或实录，交付实际取得的画面。
权限、工具或目标缺失时停止并报告实际阻塞原因，包括失败的操作和错误；不要以模拟界面或合成素材替代实录，也不要绕过权限。
将可播放成片写到当前任务目录的 result.mp4。规格为 {brief['width']}×{brief['height']}，恒定帧率
{rate.numerator}/{rate.denominator}，从零开始共 {frames} 帧，FFmpeg 的 -video_track_timescale 和
-movie_timescale 均为 {brief['ticksPerSecond']}。本机 FFmpeg 位于 {tools['ffmpeg']}。
仅在已经写出并校验 result.mp4 时报告 completed 并给出简短标题；若阻塞或失败，报告 blocked 或 failed 和实际原因。

用户任务原文如下

""" + brief["prompt"] + "\n\n" + CUE_INSTRUCTIONS
    print("codex-task-running", flush=True)
    env = dict(os.environ)
    env["PATH"] = os.pathsep.join([str(Path(tools["ffmpeg"]).parent), env.get("PATH", os.defpath)])
    call_codex(job, prompt, env, reply=report, schema=schema, task="videoTask")
    if report.is_symlink() or not report.is_file() or report.stat().st_size > 16_384:
        raise ValueError("Codex 没有返回可读的任务回执。")
    outcome = json.loads(report.read_text(encoding="utf-8"))
    reason = " ".join(outcome["reason"].split())[:340]
    if outcome["status"] == "blocked":
        raise CodexTaskBlocked(reason or "Codex 报告任务被阻塞，未给出详细原因。")
    if outcome["status"] != "completed":
        raise ValueError(reason or "Codex 报告任务失败。")
    print("codex-task-validating", flush=True)
    finish_sound(job, brief, tools["ffmpeg"], tools["ffprobe"])
    validate(job / "result.mp4", brief, tools["ffprobe"])
    title = outcome["title"].strip()[:100]
    if title:
        (job / "result-title.txt").write_text(title, encoding="utf-8")


def read_job_brief(job):
    path = job / "brief.json"
    brief = json.loads(path.read_text())
    if brief.get("revisionTarget"):
        request = job / "chat-request.txt"
        if request.is_file() and local_edit(request.read_text()):
            words = "".join(w["text"] for w in brief.get("speech", []))
            excerpt = manuscript_excerpt(brief.get("referenceManuscript"), [words])
            brief.pop("referenceManuscript", None)
            if excerpt:
                brief["referenceManuscript"] = excerpt
        else:
            brief.pop("revisionTarget")
        path.write_text(json.dumps(brief, ensure_ascii=False))
    return brief


def run():
    job = Path.cwd()
    brief = read_job_brief(job)
    if brief["mode"] == "codexTask":
        run_codex_video_task(job, brief)
        return
    ffmpeg, probe = executable("ffmpeg"), executable("ffprobe")
    frames = brief["endFrameInclusive"] - brief["startFrame"] + 1
    rate = Fraction(brief["ticksPerSecond"], brief["frameTicks"])
    env = dict(os.environ)
    env["PATH"] = os.pathsep.join([str(Path(ffmpeg).parent), env.get("PATH", os.defpath)])
    images = []
    has_reference = "--no-reference" not in sys.argv[1:]
    if brief["mode"] == "picture":
        notes = "本段时间线没有参考素材，按制作要求绘制。"
        if has_reference:
            print("reading-reference", flush=True)
            notes = read_reference(job, frames, rate, ffmpeg, env)
        print("drawing-picture", flush=True)
        direction = ("从空白画布开始，依据口播含义与用户的风格提示，原创绘制一段完整、全幅、不透明的视频。"
                     "原创设计画面构图和动效，品牌标识采用真实素材。原片只用于理解内容和节奏，成片中不使用原片或截图的像素，"
                     "不沿用拍摄者的原始镜头、抠出的人物、实拍背景或字幕底图。"
                     "以下是对参考片段的文字观察，供创作时参考。\n" + notes)
    elif brief["mode"] == "greenScreen":
        if has_reference:
            images = reference_images(job, frames, rate, ffmpeg)
        reference_note = "reference.mp4 是实际画面和声音，附图采自该视频。" if has_reference else "本段时间线没有参考素材。"
        direction = "制作绿幕叠加素材。" + reference_note + "空白处使用纯绿 #00FF00，避开人物和底部字幕。OKut 会抠去绿色。"
    else:
        raise ValueError("未知的 AI 视频生成模式。")
    prompt = f"""你为 OKut 制作这个片段。{direction}
读取当前目录 brief.json 中的用户提示词、参考口播稿、时间线起止帧、草稿画布和这段范围的口播字格。以实际口播为准。
字格起止秒数从片段开头算，estimated 标记来自识别的估算。
使用本机工具实际制作视频，可以编写并运行脚本绘制动画。只在当前任务目录工作。
输出可播放的独立画面 result.mp4，OKut 会沿用时间线的原声。技术规格为 {brief['width']}×{brief['height']}，恒定帧率 {rate.numerator}/{rate.denominator}，从零开始共 {frames} 帧，FFmpeg 的 -video_track_timescale 和 -movie_timescale 均为 {brief['ticksPerSecond']}。用 ffprobe 核对后结束。
本机 FFmpeg 位于 {ffmpeg}。保存可再次渲染画面的 scene.py，并在 handoff.md 为下一位剪辑师留下简短制作记录，包括实际用色、构图、节奏和后续改动入口。"""
    prompt += "\n" + CUE_INSTRUCTIONS
    if (job / "chat-request.txt").is_file():
        prompt += """\n请将完整的、可再次渲染的制作源码保存为 scene.py。只依赖本机工具和 brief.json，
从当前目录运行它即可生成 result.mp4，无需临时资产或其他源码。若目录已有 scene.py，在它上面按用户要求修改，
保留其他画面设计和时间安排，运行并验证结果。
chat-request.txt 是分配给当前进程的制作要求。分镜任务中，你就是本镜的创作者。围绕本镜目标自由决定画面、构图、动作和节奏。遵守用户点名的细节、现有素材与输出规格，历史作品仅供参考。
完成后，title 给出简短片名，message 直接回复这位用户，
结合他这次要什么和你实际做成了什么，自然地告诉他完成情况。回复将于 OKut 校验并成功回填之后显示。用日常剪辑对话的口吻说明时间线上能看到的实际改动。除非用户问制作细节，省略临时文件名、脚本、命令和格式校验过程。"""
        schema = job / "chat-result-schema.json"
        schema.write_text(json.dumps({"type": "object", "additionalProperties": False, "required": ["title", "message"],
                                     "properties": {"title": {"type": "string"}, "message": {"type": "string"}}}))
        call_codex(job, prompt, env, images=images, reply=job / "chat-result.json", schema=schema, chat=True)
    else:
        prompt += "完成验证后，最终回答只写成片的简短中文标题，控制在 20 个字以内。"
        call_codex(job, prompt, env, images=images, reply=job / "result-title.txt")
    finish_sound(job, brief, ffmpeg, probe)
    validate(Path("result.mp4"), brief, probe)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(130))
    try:
        if sys.argv[1:] == ["--check-codex-task"]:
            print(json.dumps(check_codex_task(), ensure_ascii=False), flush=True)
        else:
            run()
    except CodexTaskBlocked as error:
        print("codex-task-blocked:" + str(error), flush=True)
        sys.exit(1)
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print(str(error), flush=True)
        sys.exit(1)
