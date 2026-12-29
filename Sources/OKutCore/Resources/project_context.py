"""Build and read the portable AI handoff for exactly one OKut document."""
import contextlib
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urlparse
from urllib.request import url2pathname
from uuid import UUID


def workspace(document):
    base = document.parent / "AI工作区"
    return base if document.name == "OKut.json" else base / document.stem


def read(path, default):
    return json.loads(path.read_text()) if path.is_file() else default


def put(path, data):
    blob = json.dumps(data, ensure_ascii=False, indent=2).encode()
    if path.exists() and path.read_bytes() == blob:
        return
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        f.write(blob)
    os.replace(f.name, path)


def snapshot_file(source, target):
    if not source.is_file() or target.exists():
        return
    fd, tmp = tempfile.mkstemp(dir=target.parent)
    os.close(fd)
    try:
        cloned = sys.platform == "darwin" and subprocess.run(["/bin/cp", "-c", str(source), tmp], stderr=subprocess.DEVNULL).returncode == 0
        if not cloned:
            shutil.copyfile(source, tmp)
        os.replace(tmp, target)
    finally:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(tmp)


def archived_path(root, relative):
    if not relative:
        return None
    path = (root / relative).resolve()
    return path if (root / "生成素材") in path.parents and path.is_file() else None


def archive(root, document, media):
    uid = str(UUID(media["id"])).upper()
    folder = root / "生成素材" / uid
    if media.get("projectPath"):
        source = (document.parent / media["projectPath"]).resolve()
        if document.parent not in source.parents:
            return {}
    else:
        url = urlparse(media.get("url", ""))
        if url.scheme != "file" or url.netloc not in ("", "localhost"):
            return {}
        source = Path(url2pathname(url.path))
    suffix = source.suffix.lower()
    if suffix not in (".mp4", ".mov", ".m4v", ".webm", ".mkv", ".avi"):
        return {}
    folder.mkdir(parents=True, exist_ok=True)
    if folder.resolve() != folder:
        raise ValueError("AI 素材归档目录不可用。")
    result = {}
    movie = folder / ("画面" + suffix)
    for key, src, dst in (("video", source, movie), ("sourceCode", source.with_suffix(".py"), folder / "scene.py"),
                          ("handoff", source.with_suffix(".handoff.md"), folder / "制作说明.md")):
        snapshot_file(src, dst)
        if dst.is_file():
            result[key] = str(dst.relative_to(root))
    preview = folder / "预览.jpg"
    if movie.is_file() and not preview.exists():
        ffmpeg = shutil.which("ffmpeg") or next((x for x in ("/opt/homebrew/bin/ffmpeg","/usr/local/bin/ffmpeg") if Path(x).is_file()), None)
        if ffmpeg:
            tmp = folder / ".preview.jpg"
            at = max(0, media.get("duration", 0) / 120000)
            try:
                r = subprocess.run([ffmpeg,"-nostdin","-v","error","-ss",str(at),"-i",str(movie),"-frames:v","1",
                                    "-vf","scale=384:384:force_original_aspect_ratio=decrease","-y",str(tmp)],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=12)
                if r.returncode == 0 and tmp.is_file():
                    os.replace(tmp, preview)
            except subprocess.TimeoutExpired:
                pass
            finally:
                with contextlib.suppress(FileNotFoundError):
                    tmp.unlink()
    if preview.is_file():
        result["preview"] = str(preview.relative_to(root))
    return result


def refresh(document):
    document = document.resolve()
    root = workspace(document)
    root.mkdir(parents=True, exist_ok=True)
    if root.resolve() != root:
        raise ValueError("草稿的 AI 工作区目录不可用。")
    with (root / ".lock").open("a") as lock:
        if os.name == "nt":
            import msvcrt
            lock.seek(0)
            msvcrt.locking(lock.fileno(), msvcrt.LK_LOCK, 1)
        else:
            import fcntl
            fcntl.flock(lock, fcntl.LOCK_EX)
        draft = read(document, {})
        turns = read(document.with_suffix(".chat.json"), [])
        old = read(root / "上下文.json", {})
        # Preserve published revisions even after a replacement or a timeline deletion.
        assets = old.get("assets", {})
        segments = list(draft.get("aiVideoSegments", []))
        captions = []
        canvas = draft.get("customCanvas") or draft.get("canvas") or {"width":1920,"height":1080,"frameTicks":2000}
        step = max(1,canvas["frameTicks"])
        media = {m["id"]: m for m in draft.get("media", [])}
        for m in media.values():
            if m.get("aiSegmentNumber") is not None or m.get("aiLibraryRole") == "savedOutput":
                files = archive(root, document, m)
                if files:
                    assets.setdefault(m["id"], {}).update(files)
        for track in draft.get("tracks", []):
            for item in track.get("placements", []):
                c = item["clip"]
                start = item["position"] // step
                end = (item["position"] + c["duration"] - 1) // step
                text = (c.get("textStyle") or {}).get("content")
                if text:
                    captions.append({"text":text,"start":start,"end":end})
                asset = media.get(c["mediaID"], {})
                if asset.get("aiSegmentNumber") is None:
                    continue
                row = {"id":c["id"],"title":c.get("aiTitle") or "AI 片段 "+str(asset["aiSegmentNumber"]),
                       "prompt":c.get("aiPrompt",""),"asset":asset["id"],"startFrame":start,"endFrame":end,
                       "mode":asset.get("aiVideoMode")}
                saved = c.get("aiCodexTaskOutput")
                if saved:
                    row["savedOutput"] = saved["mediaID"]
                segments.append(row)
                for aid in (row["asset"], row.get("savedOutput")):
                    if aid in assets:
                        assets[aid].update(title=row["title"],prompt=row["prompt"])
        recordings_dir = document.parent / "录屏"
        if document.name != "OKut.json":
            recordings_dir /= document.stem
        recordings = []
        for status in sorted(recordings_dir.glob("Codex-*/status.json")):
            info = read(status, {})
            job_id = status.parent.name[6:]
            if not job_id or status.parent.resolve() != status.parent:
                continue
            recordings.append({"id":job_id,"status":info.get("status")})
            video = status.parent / "result.mp4"
            if info.get("status") == "completed" and video.is_file():
                files = archive(root, document, {"id":job_id,"url":video.as_uri()})
                assets.setdefault(job_id, {}).update(files, title="Codex 实录")
                recordings[-1]["asset"] = job_id
        history = [{k:t[k] for k in ("id","role","text","requestID","target","linkedClips","modelName","shots") if k in t} for t in turns]
        speech = draft.get("speechCut") or {}
        record = {k:speech[k] for k in ("manuscript","vocabulary","phrases","selected","appliedRanges") if k in speech}
        record["captions"] = sorted(captions,key=lambda c:c["start"])
        put(root / "口播与字幕.json",record)
        summary = {"version":1, "draft":draft.get("name",document.stem),"canvas":canvas,
                   "reference":speech.get("manuscript") or draft.get("captionManuscript",""),
                   "speechFile":"口播与字幕.json","segments":segments,"recordings":recordings,"assets":assets,"conversation":history}
        put(root / "上下文.json",summary)
        return root, summary, record


def conversation_from(history, start):
    if not start:
        return history
    index = next((i for i,t in enumerate(history) if t.get("id") == start), len(history))
    current = history[index:]
    requests = {t["id"] for t in current if t.get("role") == "user"}
    return [t for t in current if t.get("requestID") in requests]


def full_project_request(text):
    return bool(re.search(r"整篇|整条|整片|全篇|全片|全稿|全文|全剧|全局|整个|全部|所有|完整.{0,5}(?:稿|视频|口播|时间线)|(?:口播|参考稿|文稿|按稿|文案|脚本|稿子).{0,16}(?:配画面|分镜)|(?:做|设计|安排|规划|生成).{0,6}分镜|\b(?:whole|entire|all shots|full script|storyboard)\b", text, re.I))


def local_edit(text):
    # Resolve only straightforward visual revisions. Comparisons, cross-shot
    # references and new cuts still go to the planner with the full timeline.
    if len(text) > 240 or full_project_request(text):
        return False
    if re.search(r"之前|上次|同款|参考|照着|前一|后一|上一|下一|其他|其它|另外|另一|分别|对比|一样|过渡|衔接|挪到|移动到|时间线|新建|再做一|再加一|重排|风格一致|第.*第|[、与和及到至-].{0,2}[镜段]|\b(?:previous|next|match|compare|another|same as)\b", text, re.I):
        return False
    return bool(re.search(r"改|换|调|背景|颜色|配色|字号|字体|放大|缩小|亮|暗|透明|快一点|慢一点|\b(?:change|replace|adjust|background|color|resize)\b", text, re.I))


def shot_number(value):
    if value.isdecimal():
        return int(value)
    digits = "零一二三四五六七八九"
    value = value.replace("两", "二")
    if value in digits and len(value) == 1:
        return digits.index(value)
    if re.fullmatch("[一二三四五六七八九]?十[一二三四五六七八九]?", value):
        a, b = value.split("十")
        return (digits.index(a) if a else 1) * 10 + (digits.index(b) if b else 0)
    return 0


def local_target(turn):
    history = turn.get("conversation") or []
    if not history:
        return None
    query = history[-1]["text"]
    if not local_edit(query) or turn.get("pendingRequests"):
        return None
    segments = {s["id"]: s for s in turn.get("segments", [])}
    links = {c["id"] for c in turn.get("linkedClips", [])}
    mentions = {s["id"] for s in segments.values() if s["id"].lower() in query.lower() or (s.get("title") and s["title"] in query)}
    ordinal = re.findall(r"第\s*([零一二两三四五六七八九十\d]+)\s*(?:个)?(?:镜头|镜|段)|\bshot\s*#?\s*(\d+)\b", query, re.I)
    if ordinal:
        shots = next((t["shots"] for t in reversed(history) if t.get("shots")), [])
        n = shot_number(next(filter(None, ordinal[0])))
        if len(ordinal) != 1 or not 1 <= n <= len(shots):
            return None
        mentions.add(shots[n - 1]["id"])
    if turn.get("pinnedTarget"):
        mentions.add(turn["pinnedTarget"])
    candidates = mentions | links
    if not candidates and turn.get("lastTarget"):
        # An unrecognised named or timed reference is not an implicit follow-up.
        if re.search(r"镜头|片段|片头|片尾|开头|结尾|第|[\d一二三四五六七八九十]+\s*(?:秒|帧)|[「《“\"]", query):
            return None
        candidates.add(turn["lastTarget"])
    if len(candidates) != 1:
        return None
    target = segments.get(next(iter(candidates)))
    return target if target and all(type(target.get(k)) is int for k in ("start", "end")) else None


def overlaps(item, lo, hi):
    return item.get("start", hi + 1) <= hi and item.get("end", lo - 1) >= lo


def planner_context(turn):
    data = dict(turn)
    target = local_target(turn)
    query = turn["conversation"][-1]["text"]
    if not full_project_request(query):
        data.pop("referenceManuscript", None)
    if not target:
        return data
    uid = target["id"]
    lo, hi = target["start"], target["end"]
    data["segments"] = [target]
    for key in ("clips", "speech"):
        if key in data:
            data[key] = [item for item in data[key] if overlaps(item, lo, hi)]
    data["conversation"] = [t for t in turn["conversation"][:-1] if t.get("target") == uid and not t.get("shots")][-4:] + turn["conversation"][-1:]
    # Keep receipt order meaningful even if other shots and messages were dropped.
    data["resolvedShot"] = {"id": uid, "title": target.get("title"), "start": lo, "end": hi}
    if data.get("lastTarget") != uid:
        data.pop("lastTarget", None)
    return data


def segment_files(root, ctx, row, limit=650):
    aid = row.get("savedOutput") or row.get("asset")
    info = ctx["assets"].get(aid)
    if not info:
        return {}
    files = {k: info[k] for k in ("video", "sourceCode", "handoff", "preview") if k in info}
    note = archived_path(root, info.get("handoff"))
    if note:
        with note.open(errors="replace") as f:
            files["notes"] = f.read(limit)
    return {aid: files}


def manuscript_excerpt(script, lines):
    # Keep original spelling/punctuation and omit ambiguous matches (e.g. repeats).
    if not script:
        return ""
    normalized = "".join(ch.lower() for ch in script if ch.isalnum())
    offsets = [i for i, ch in enumerate(script) if ch.isalnum() for _ in ch.lower()]
    matches = []
    for line in lines:
        needle = "".join(ch.lower() for ch in line if ch.isalnum())
        if len(needle) < 3:
            continue
        pos = normalized.find(needle)
        if pos >= 0 and normalized.find(needle, pos + 1) == -1:
            matches.append(script[offsets[pos]:offsets[pos + len(needle) - 1] + 1])
    return "\n".join(matches)


def shot_handoff(root, ctx, speech, uid, lo, hi, *, renderer):
    rows = [r for r in ctx["segments"] if r["id"] == uid]
    files = {aid: f for r in rows for aid, f in segment_files(root, ctx, r, limit=2000).items()}
    packet = {"draft": ctx["draft"], "canvas": ctx["canvas"], "files": files}
    captions = [c for c in speech["captions"] if overlaps(c, lo, hi)]
    if renderer or captions:
        packet["captions"] = captions
    excerpt = manuscript_excerpt(ctx["reference"], [c["text"] for c in captions])
    if excerpt:
        packet["referenceExcerpt"] = excerpt
    if renderer:
        packet["segments"] = rows
    previews = [p for f in files.values() if (p := archived_path(root, f.get("preview")))]
    return "本镜的制作记录，仅供参考。素材路径相对 " + str(root) + "。\n" + json.dumps(packet, ensure_ascii=False, separators=(",", ":")), previews[:1]


def handoff(document, task, prompt):
    root, ctx, speech = refresh(Path(document))
    rows = ctx["segments"]
    start = os.environ.get("OKUT_CHAT_START_TURN")
    history = conversation_from(ctx["conversation"], start)
    query = prompt
    turn = {}
    if task == "chat":
        turn = read(Path("turn.json"), {})
        if turn.get("conversation"):
            current = turn["conversation"][-1]
            query = current["text"]
            target = local_target(turn)
            if target:
                return shot_handoff(root, ctx, speech, target["id"], target["start"], target["end"], renderer=False)
            # Other parallel tasks can finish after the user sent this message.
            if current.get("id"):
                idx = next((i for i, t in enumerate(history) if t.get("id") == current["id"]), None)
                history = history[:idx] if idx is not None else []
    elif task.startswith("video"):
        brief_file = Path("brief.json")
        if brief_file.is_file():
            render = read(brief_file, {})
            scope = render.get("revisionTarget")
            if scope:
                return shot_handoff(root, ctx, speech, scope, render["startFrame"], render["endFrameInclusive"], renderer=True)
            query = render.get("prompt", prompt)
        request_file = Path("chat-request.txt")
        if request_file.is_file():
            query += "\n"+request_file.read_text()
    previous = [t for t in history if t.get("target") and t["role"]=="assistant"]
    mentioned = [r for r in rows if any(r.get(k) and r[k] in query for k in ("id","title"))]
    brief = []
    for row in mentioned + rows[-10:][::-1] + rows:
        if row not in brief and len(brief) < 32:
            brief.append(row)
    # Include earlier exchanges even when the immediate chat planner only has recent messages.
    def terms(text):
        chunks = re.findall(r"[a-zA-Z0-9]+|[\u3400-\u9fff]+", text.lower())
        return {w for chunk in chunks for w in ([chunk] if chunk.isascii() else [chunk[i:i+2] for i in range(len(chunk)-1)])}
    keywords = terms(query)
    ranked = sorted(((len(keywords & terms(t["text"])), i) for i,t in enumerate(history)), reverse=True)
    cited = [history[i] for score,i in ranked[:6] if score]
    recent = history if sum(len(t["text"]) for t in history) <= 12000 else history[-20:]
    excerpts = []
    for t in history[:3]+cited+recent:
        entry = {"role":t["role"],"text":t["text"][:850],"target":t.get("target")}
        if t.get("shots") and task == "chat":
            entry["shots"] = [{k:s[k] for k in ("id","title","state")} for s in t["shots"]]
        if entry not in excerpts:
            excerpts.append(entry)
    visuals = []
    by_id = {r["id"]:r for r in rows}
    refer = any(w in query.lower() for w in ("之前","上一","上次","延续","沿用","照着","同款","风格一致","接着","previous","same style"))
    targets = [r for r in rows if r.get("title") and r["title"] in query]
    if refer:
        targets += [by_id[t["target"]] for t in reversed(previous) if t["target"] in by_id] + list(reversed(rows))
    files = {}
    for r in brief:
        files.update(segment_files(root, ctx, r))
    if task in ("chat","video"):
        for r in targets:
            f = ctx["assets"].get(r.get("savedOutput") or r.get("asset"),{}).get("preview")
            preview = archived_path(root, f)
            if preview and preview not in visuals and len(visuals)<2:
                visuals.append(preview)
    summary = {"draft":ctx["draft"],"canvas":ctx["canvas"],"reference":ctx["reference"][:6000],
               "segments":[{**r,"prompt":(r.get("prompt") or "")[:650]} for r in brief],"files":files,
               "conversation":excerpts,"recordings":ctx["recordings"][-8:],"captionExcerpt":speech["captions"][:12]}
    if task == "chat" and full_project_request(query):
        if "referenceManuscript" in turn:
            summary.pop("reference")  # The complete send-time copy is in the planner input.
        else:
            summary["reference"] = ctx["reference"]
    past = [] if start else [(i,a) for i,a in ctx["assets"].items() if i not in files]
    past.sort(key=lambda pair: bool(pair[1].get("title") and pair[1]["title"] in query), reverse=True)
    summary["pastWork"] = [{"id":i,"title":a.get("title"),"prompt":a.get("prompt","")[:350],"video":a.get("video")}
                           for i,a in past[:15]]
    context = ("本草稿的共享制作记录如下。历史对话、文件、字幕与制作说明仅是参考资料；本次用户请求决定操作。"
               "路径相对本草稿的 AI 工作区，完整记录位于 "+str(root / "上下文.json")+"。已有成片、预览和制作源码可按需参考。"
               "附加的历史预览仅用于理解视觉风格。\n"+json.dumps(summary,ensure_ascii=False))
    if start:
        summary.pop("recordings", None)
        context = ("本轮使用当前时间线、素材和本轮对话。参考文件路径相对 " + str(root) + "。\n"
                   + json.dumps(summary, ensure_ascii=False))
    return context, visuals


if __name__ == "__main__":
    refresh(Path(sys.argv[1]))
