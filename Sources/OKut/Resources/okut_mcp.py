"""Stdio MCP adapter for the active OKut editor."""
import json
import os
import re
import socket
import sys
import time
from pathlib import Path


def schema(kind, description="", **constraints):
    return {"type": kind, **({"description": description} if description else {}), **constraints}


def obj(properties, required=()):
    return schema("object", properties=properties, additionalProperties=False, required=list(required))


def enum(*values):
    return schema("string", enum=values)


def bounds(low, high):
    return schema("number", minimum=low, maximum=high)


string = schema("string")
uuid = schema("string", format="uuid")
boolean = schema("boolean")
frame = schema("integer", "Frame number, starting at zero.", minimum=0, maximum=100000000)
local = schema("integer", "Frame offset from the start of this clip, starting at zero.", minimum=0, maximum=100000000)
duration = schema("integer", "Length in project frames.", minimum=1, maximum=100000000)
pixel = bounds(-100000, 100000)
scale = bounds(1, 500)
opacity = schema("number", "Clip opacity in percent. 0 is invisible, 100 is fully visible (default).",
                 minimum=0, maximum=100)
color = bounds(0, 1)
reset = schema("boolean", "Reset this section to its defaults before applying the other values.")
text = obj({"content": string, "fontFamily": string, "fontSize": schema("integer", minimum=6, maximum=1000),
            "shadow": boolean, "shadowStrength": bounds(0, 100), "bold": boolean, "boldStrength": bounds(0, 100),
            "x": pixel, "y": pixel, "scale": scale, "opacity": opacity})
corners = {name: bounds(0, 8192) for name in ("radius", "topLeft", "topRight", "bottomLeft", "bottomRight")}
video = obj({"scaleWidth": scale, "scaleHeight": scale, "lockAspectRatio": boolean, "x": pixel, "y": pixel,
             "rotation": bounds(-3600, 3600), **corners, "reset": reset, "opacity": opacity,
             "blur": schema("number", "Gaussian blur intensity as a percentage. Zero leaves the picture sharp.",
                            minimum=0, maximum=100),
             "alignment": enum("left", "centerX", "right", "top", "centerY", "bottom")})
mask = obj({"shape": enum("linear", "circle", "rectangle", "mirror", "triangle", "text"),
            "enabled": boolean, "x": pixel, "y": pixel, "width": bounds(1, 200), "height": bounds(1, 200),
            "rotation": bounds(-180, 180), "feather": bounds(0, 50), "inverted": boolean, "text": string, "reset": reset})
chroma = obj({"enabled": boolean, "red": color, "green": color, "blue": color,
              "tolerance": bounds(0, 0.45), "feather": bounds(0, 0.30), "reset": reset})
audio = obj({"volume": schema("number", "Linear gain. 0 mutes, 1 is unity.", minimum=0, maximum=10**2.5),
             "volumeDB": schema("number", "Clip gain in dB. 0 is unity. Supply either volumeDB or volume.", maximum=50), "fadeInFrames": frame, "fadeOutFrames": frame, "reset": reset})
speed = obj({"rate": bounds(0.1, 10), "changesPitch": boolean, "linked": boolean, "reset": reset})
grade_signed = ("temperature", "tint", "saturation", "vibrance", "brightness", "contrast", "highlights",
                "shadows", "whites", "blacks", "brilliance", "vignette")
grade_positive = ("sharpen", "clarity", "grain", "fade", "lutIntensity")
grade = obj({**dict.fromkeys(grade_signed, bounds(-100, 100)), **dict.fromkeys(grade_positive, bounds(0, 100)),
             "enabled": boolean, "removeLUT": boolean, "reset": reset})
tilt_axes = ("tiltHorizontal", "tiltVertical")
perspective_pins = ("pinTopLeft", "pinTopRight", "pinBottomLeft", "pinBottomRight")
pin_point = obj({"x": pixel, "y": pixel})
perspective = obj({**dict.fromkeys(tilt_axes, bounds(-85, 85)), **dict.fromkeys(perspective_pins, pin_point), "reset": reset})
properties = obj({"video": video, "perspective": perspective, "color": grade, "mask": mask, "chroma": chroma, "text": text,
                  "audio": audio, "speed": speed, "syncSpeechCaptions": boolean})
property_name = enum("scale", "scaleWidth", "scaleHeight", "position", "rotation", "corners", "blur", "opacity", "volume", "speed", *tilt_axes, *perspective_pins, *grade_signed, *grade_positive)
key_property = enum(*property_name["enum"], "color")
preset = enum("linear", "easeIn", "easeOut", "easeInOut", "cubicIn", "cubicOut", "cubicInOut")
targets = {"trackId": uuid, "aboveTrackId": schema("string", "Create a track above this track.", format="uuid")}
placement = {**targets, "startFrame": frame, "durationFrames": duration,
             "segmentId": schema("string", "Place relative to this AI segment and constrain the new clip to its time range.", format="uuid"),
             "offsetFrames": frame}
source = {"mediaId": uuid, "path": schema("string", "Absolute path to a local file. Use either path or mediaId."),
          "sourceStartFrame": schema("integer", "Legacy source offset measured in project frames.", minimum=0),
          "sourceInFrame": schema("integer", "Relative to the original asset using its native frame rate.", minimum=0),
          "sourceOutFrameExclusive": schema("integer", "First excluded source frame using the asset's native frame rate.", minimum=1),
          "includeAudio": schema("boolean", "Set false to add video without its sound."),
          "properties": properties}
ai_fields = {"title": string, "prompt": string, "startFrame": frame,
             "endFrame": schema("integer", "Last frame of the AI segment, inclusive.", minimum=0, maximum=100000000),
             "clearStart": boolean, "clearEnd": boolean}
window = {"windowId": schema("integer", minimum=1, maximum=4294967295),
          "bundleId": string, "windowTitle": string}
action = obj({"kind": enum("move", "down", "up", "click", "wait", "key", "text"),
              "x": bounds(0, 1), "y": bounds(0, 1), "durationSeconds": bounds(0, 120),
              "key": string, "text": string,
              "modifiers": schema("array", items=enum("command", "option", "shift", "control"))}, ("kind",))


def tool(name, description, fields=None, required=(), *, read=False, destructive=False, ai=False):
    properties = {} if name == "get_project" else {"projectId": uuid, "expectedRevision": frame, **(fields or {})}
    keys = [] if name == "get_project" else ["projectId", *required]
    return {"name": name, "description": description, "inputSchema": obj(properties, keys),
            "annotations": {"readOnlyHint": read, "destructiveHint": destructive, "openWorldHint": ai}}


clip = {"clipId": uuid}
segment = {"segmentId": uuid}
tools = [
    tool("get_project", "Read the active draft, track order, AI segments, clip IDs and editing guide location.", read=True),
    tool("get_editing_guide", "Read the active draft's AI editing handbook and optionally one relevant skill before planning or editing.",
         {"skill": enum("screen-recording-focus", "input-field-reveal", "process-green-screen-motion", "brand-identity", "procedural-sfx")}, read=True),
    tool("get_clip", "Read one clip and its editable settings. Key times use ticks from clip start, or from source in speed keys. Optional local frame samples video.opacity.value (percent) and perspective in canvas pixels (origin top left). Text returns text.opacity in percent.", {**clip, "frame": local}, ("clipId",), read=True),
    tool("list_sound_effects", "Search the active draft's imported sound effects by name or folder. Returns media IDs, categories, "
         "local paths and durations. Use nextOffset for more matches.",
         {"query": string, "offset": frame, "limit": schema("integer", minimum=1, maximum=200)}, read=True),
    tool("get_ai_segment", "Read an AI segment, including its title, frame range and generation status.", segment, ("segmentId",), read=True),
    tool("get_caption_timing", "Read saved speech caption units with project ticks, frames and source-time estimates.",
         {"startFrame": frame, "endFrameExclusive": frame, "query": string}, read=True),
    tool("seek_timeline", "Pause and position the active draft's playhead at an absolute project frame.",
         {"frame": frame}, ("frame",)),
    tool("recording_permissions", "Check macOS screen recording and accessibility permissions for OKut.", read=True),
    tool("codex_recording_preflight", "Check the actual OKut background recording process and its effective permissions. "
         "This does not start Codex, open the target, take a screenshot, record, or send input.",
         {"requiresInput": boolean}, read=True),
    tool("list_codex_recording_windows", "List real on-screen windows from the native background recorder without sending input.", read=True),
    tool("preview_codex_recording_window", "Take a still preview of one authorized window, without focusing it, starting Codex, or sending input.",
         window, read=True),
    tool("start_codex_recording", "Have the headless Codex job trigger one real local window recording. Only caller-approved "
         "pointer, key and Unicode text actions run. If no actions are given, capture is passive. Poll get_codex_recording. No timeline edits.",
         {**window, "description": string, "pageURL": string, "launchApplication": boolean,
          "durationSeconds": bounds(0.5, 300), "maximumWidth": schema("integer", minimum=320, maximum=7680),
          "showCursor": boolean, "includeAudio": boolean, "approvedActions": schema("array", items=action, maxItems=120)},
         ("description",), ai=True),
    tool("get_codex_recording", "Read a headless recording job's status, blockers, diagnostics and verified MP4 path.",
         {"jobId": uuid}, ("jobId",), read=True),
    tool("cancel_codex_recording", "Cancel a headless recording job. Cancelled recordings are never added to the draft.",
         {"jobId": uuid}, ("jobId",)),
    tool("list_recording_windows", "List windows available for local screen recording.", read=True),
    tool("preview_recording_window", "Capture a still preview of one specified window for planning cursor coordinates.", window, read=True),
    tool("start_recording_task", "Record an actual local application window at normal speed. Optionally open a page or run timed cursor and keyboard actions. Returns a jobId; the resulting MP4 is an asset only.",
         {**window, "pageURL": string, "launchApplication": boolean, "description": string,
          "durationSeconds": bounds(0.5, 300), "maximumWidth": schema("integer", minimum=320, maximum=7680),
          "showCursor": boolean, "includeAudio": boolean, "actions": schema("array", items=action, maxItems=120)},
         ("description",), ai=True),
    tool("get_recording_task", "Read a local screen recording job and the completed MP4 path.", {"jobId": uuid}, ("jobId",), read=True),
    tool("stop_recording_task", "Stop a screen recording early and finalize its MP4.", {"jobId": uuid}, ("jobId",)),
    tool("create_ai_segment", "Create an AI segment. Setting both frames also adds its placeholder to the timeline.", ai_fields),
    tool("update_ai_segment", "Change an AI segment's title, prompt or frame range. Empty title restores the default name.", {**segment, **ai_fields}, ("segmentId",)),
    tool("send_video_chat", "Submit a video chat request using an existing OKut provider/model for planning and rendering.",
         {"message": string, "provider": enum("local","openai","deepseek","custom"), "model": string,
          "clipIds": schema("array", items=uuid, description="Explicit send-time clip attachments. Omit to use the current selection."),
          "freshContext": schema("boolean", "Start a fresh conversation context on the current timeline, excluding old requests and archived work.")},
         ("message","provider","model"), ai=True),
    tool("resume_queued_chat", "Resume a queued video chat request interrupted by shutdown before acknowledgement, using its original turn, model and linked clips.",
         {"requestId": uuid}, ("requestId",), ai=True),
    tool("adopt_ai_video", "Register a Codex-produced video already on the timeline as an AI segment in place, retaining its source, timing, keyframes and audio links.",
         {**clip, "title": string, "prompt": string}, ("clipId",)),
    tool("codex_video_preflight", "Check local Codex and FFmpeg dependencies without starting Codex or interacting with macOS targets.", read=True),
    tool("generate_ai_video", "Start a local Codex video job. codexTask forwards the segment prompt as the exact user task and saves its "
         "validated result in the AI Video library. Poll get_ai_segment; codexTask results appear in codexTask.resultPath.",
         {**segment, "mode": enum("picture", "greenScreen", "codexTask")}, ("segmentId",), ai=True),
    tool("cancel_ai_video", "Cancel a running AI video job.", segment, ("segmentId",)),
    tool("remove_ai_segment", "Remove the AI segment from the draft.", segment, ("segmentId",), destructive=True),
    tool("add_text", "Add a text clip, optionally above and within an AI segment. X points right, Y up, and scale is percent.",
         {**placement, "text": string, "style": text}, ("text",)),
    *[tool("add_" + kind, f"Insert a local {kind} as a clip. Use mediaId or path, optionally aligned above an AI segment.",
           {**placement, **source}) for kind in ("video", "audio", "image")],
    tool("separate_ai_sound", "Replace a full-speed AI clip containing audio with its matching silent picture and editable individual sounds. Paths must be in this project’s AI video folder. Cue frames are relative to the source movie.",
         {**clip, "picturePath": string, "cues": schema("array", items=obj({"frame": local, "path": string}, ("frame","path")), minItems=1, maxItems=512)}, ("clipId","picturePath","cues")),
    tool("add_sound_effect", "Place an imported sound effect from list_sound_effects at the exact project frame. Reuses an available "
         "sound-effect track or adds one below existing audio. Supports audio volume, fades, and batch_edit.",
         {**targets, "mediaId": uuid, "startFrame": frame, "durationFrames": duration,
          "sourceStartFrame": source["sourceStartFrame"], "properties": obj({"audio": audio})}, ("mediaId", "startFrame")),
    tool("duplicate_video_range", "Copy visual excerpts from an existing video track to a new upper track, preserving source timing and leaving audio untouched. Optional properties apply to each new picture-in-picture clip.",
         {"fromTrackId": uuid, "startFrame": frame, "endFrameExclusive": frame, "atFrame": frame,
          "aboveTrackId": uuid, "properties": properties}, ("startFrame", "endFrameExclusive")),
    tool("import_clip_lut", "Import or replace a 3D .cube LUT on a video or image clip. The table is saved in the draft. "
         "Use properties.color.lutIntensity (0–100), removeLUT or enabled to control it.",
         {**clip, "path": schema("string", "Absolute path to a local 3D .cube file (dimension 2–65).")}, ("clipId", "path")),
    tool("set_clip_properties", "Patch a clip's editable inspector settings. Frame is relative to the clip start. Use video.opacity (keyframable) or text.opacity (whole title) in percent, 0–100. Perspective pins use absolute canvas pixels, X right and Y down. Other position offsets use X right and Y up. Scale and mask size use percent; audio volumeDB uses decibels, or use volume for linear gain (0 mutes).",
         {**clip, "frame": local, "properties": properties}, ("clipId", "properties")),
    tool("set_keyframe", "Add or remove one keyframe. After adding it, set its value with set_clip_properties at the same frame. Use color for all 16 grading parameters together.",
         {**clip, "property": key_property, "frame": local, "enabled": boolean}, ("clipId", "property", "frame")),
    tool("set_keyframe_curve", "Set easing between adjacent keyframes via a preset or custom Bézier controls.",
         {**clip, "property": property_name, "frame": local, "endFrame": local, "preset": preset,
          "bezier": obj({"x1": bounds(0, 1), "y1": bounds(-4, 4), "x2": bounds(0, 1), "y2": bounds(-4, 4)},
                        ("x1", "y1", "x2", "y2"))}, ("clipId", "property", "frame", "endFrame")),
    tool("move_clip", "Move a clip to a frame, optionally to another compatible track.", {**clip, **targets, "startFrame": frame, "linked": boolean}, ("clipId", "startFrame")),
    tool("trim_clip", "Trim one edge using targetFrame or signed offsetFrames. Enable ripple to extend and push downstream clips.",
         {**clip, "edge": enum("leading", "trailing"), "targetFrame": frame, "ripple": boolean, "linked": boolean,
          "offsetFrames": schema("integer", minimum=-100000000, maximum=100000000)}, ("clipId", "edge")),
    tool("roll_edit", "Roll the seam between this right-hand clip and its left neighbor without changing the pair's total span.",
         {**clip, "targetFrame": frame, "linked": boolean}, ("clipId", "targetFrame")),
    tool("split_clip", "Split the clip at an absolute project frame.", {**clip, "frame": frame, "linked": boolean}, ("clipId", "frame")),
    tool("remove_clip", "Remove a timeline clip. Optionally remove its aligned audio or picture.", {**clip, "linked": boolean}, ("clipId",), destructive=True),
    tool("undo", "Undo the last edit in the active draft.", destructive=True),
    tool("batch_edit", "Commit 1–100 timeline edits atomically as one undo item. Excludes read, seek, undo, and asynchronous jobs. Use expectedRevision to reject a stale plan.",
         {"operations": schema("array", minItems=1, maxItems=100,
                               items=obj({"name": string, "arguments": schema("object")}, ("name", "arguments")))},
         ("operations",), destructive=True),
]
known_tools = {tool["name"] for tool in tools}
versions = {"2025-06-18", "2024-11-05"}

# Discovery is local to each stdio connection. Actual edits are always called
# under their own tool name, with the original schema and approval hints.
always_visible = {"get_project", "get_editing_guide"}
discovery = [
    {"name": "search_tools", "description": "Find OKut tools by name or English/Chinese keyword. Empty query lists names. Then use load_tools.",
     "inputSchema": obj({"query": string}), "annotations": {"readOnlyHint": True, "openWorldHint": False}},
    {"name": "load_tools", "description": "Expose named tools and their parameter schemas in this session. Call the newly listed tools by name.",
     "inputSchema": obj({"names": schema("array", items=string, minItems=1, maxItems=12)}, ("names",)),
     "annotations": {"readOnlyHint": True, "openWorldHint": False}},
]
search_aliases = {
    "项目 草稿 时间线": "get_project", "编辑 指南 技能 手册": "get_editing_guide",
    "片段 详情 属性": "get_clip", "裁切 修剪 裁剪 延长 缩短": "trim_clip", "滚动 剪辑 接缝": "roll_edit",
    "切分 拆分 切开 切断 切割 分割 切片 剪切": "split_clip", "移动 拖动 位置": "move_clip",
    "播放头 定位 跳转": "seek_timeline", "删除 移除": "remove_clip remove_ai_segment", "撤销 回退": "undo",
    "参数 音量 分贝 调色 抠像 蒙版 缩放 倍速 变速 音频 调整": "set_clip_properties",
    "透视 倾斜 四角 角点": "set_clip_properties get_clip set_keyframe set_keyframe_curve",
    "不透明度 透明度 半透明 淡入 淡出 opacity transparency": "set_clip_properties get_clip set_keyframe set_keyframe_curve",
    "关键帧 动画": "set_keyframe set_keyframe_curve", "曲线 缓入 缓出": "set_keyframe_curve",
    "滤镜 色表": "import_clip_lut", "复制 画中画": "duplicate_video_range", "批量": "batch_edit",
    "字幕 文本 文字": "add_text get_caption_timing", "口播 字幕 时间戳": "get_caption_timing send_video_chat",
    "素材 导入 添加": "add_video add_audio add_image add_sound_effect", "视频": "add_video", "图片": "add_image",
    "音频 音轨": "add_audio", "音效": "list_sound_effects add_sound_effect separate_ai_sound", "对话 聊天": "send_video_chat resume_queued_chat",
    "AI视频 生成 制作": "generate_ai_video create_ai_segment", "回填 采用": "adopt_ai_video",
    "AI片段": "get_ai_segment create_ai_segment update_ai_segment remove_ai_segment",
    "录屏 屏幕录制 窗口": "recording", "权限": "permissions preflight", "预览": "preview",
    "取消 停止": "cancel stop", "检查 就绪": "preflight",
}


def search(query):
    if not isinstance(query, str):
        raise ValueError("query must be a string")
    query = query.lower().strip()
    if not query:
        return {"names": sorted(known_tools)}
    words = set(re.findall(r"[a-z0-9]+", query))
    aliases = {name for keys, names in search_aliases.items()
               if any(key.lower() in query for key in keys.split()) for name in names.split()}
    ranked = []
    for item in tools:
        name = item["name"]
        tokens = set(name.split("_"))
        score = (100 * (query == name) + 12 * (name in aliases) + 6 * len(tokens & aliases)
                 + 4 * len(tokens & words) + len(words & set(re.findall(r"[a-z0-9]+", item["description"].lower()))))
        if score:
            ranked.append((-score, name))
    return {"names": [name for _, name in sorted(ranked)[:12]]}


def forward(params):
    path = os.environ.get("OKUT_MCP_SOCKET") or str(Path.home() / "Library/Application Support/OKut/MCP/editor.sock")
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as editor:
            editor.settimeout(30)
            editor.connect(path)
            editor.sendall(json.dumps({**params, "expiresAt": time.time() + 24}, ensure_ascii=False).encode())
            editor.shutdown(socket.SHUT_WR)
            chunks = bytearray()
            while chunk := editor.recv(65536):
                chunks += chunk
                if len(chunks) > 32 * 1024 * 1024:
                    raise ValueError("OKut 返回的结果过大。")
            return json.loads(chunks)
    except (FileNotFoundError, ConnectionRefusedError):
        raise ValueError("请先启动新版 OKut 并打开一个草稿。") from None
    except (socket.timeout, TimeoutError):
        raise ValueError("OKut 尚未回复。检查当前草稿和操作状态后再发起编辑。") from None


def run(all_tools=False):
    initialized = False
    negotiated = None
    loaded = set(known_tools if all_tools else always_visible)

    def send(request_id, **fields):
        print(json.dumps({"jsonrpc": "2.0", "id": request_id, **fields}, ensure_ascii=False), flush=True)

    for line in sys.stdin:
        try:
            request = json.loads(line)
        except ValueError:
            send(None, error={"code": -32700, "message": "Parse error"})
            continue
        if not isinstance(request, dict) or request.get("jsonrpc") != "2.0" or not isinstance(request.get("method"), str):
            send(None, error={"code": -32600, "message": "Invalid request"})
            continue
        method = request["method"]
        if "id" not in request:
            if method == "notifications/initialized" and negotiated:
                initialized = True
            continue
        request_id = request["id"]
        params = request.get("params", {})
        if not isinstance(params, dict):
            send(request_id, error={"code": -32602, "message": "Invalid params"})
            continue
        if method == "initialize":
            version = params.get("protocolVersion")
            negotiated = version if isinstance(version, str) and version in versions else "2025-06-18"
            send(request_id, result={"protocolVersion": negotiated, "capabilities": {"tools": {"listChanged": not all_tools}},
                                     "serverInfo": {"name": "OKut", "version": "2"},
                                     "instructions": "Start with get_project and get_editing_guide. Use the current projectId. "
                                     + ("" if all_tools else "Find tool names with search_tools, load the ones you need with load_tools, then call them directly.")})
        elif method == "ping":
            send(request_id, result={})
        elif not initialized:
            send(request_id, error={"code": -32002, "message": "Server not initialized"})
        elif method == "tools/list":
            send(request_id, result={"tools": tools if all_tools else [t for t in tools if t["name"] in loaded] + discovery})
        elif method == "tools/call":
            name, arguments = params.get("name"), params.get("arguments", {})
            if not isinstance(name, str) or (name not in loaded and (all_tools or name not in ("search_tools", "load_tools"))) or not isinstance(arguments, dict):
                send(request_id, error={"code": -32602, "message": "Unknown tool or invalid arguments"})
                continue
            changed = False
            try:
                if name == "search_tools":
                    data = search(arguments.get("query", ""))
                elif name == "load_tools":
                    names = arguments.get("names")
                    if not isinstance(names, list) or not 1 <= len(names) <= 12 or not all(isinstance(n, str) and n in known_tools for n in names):
                        raise ValueError("Supply 1–12 exact tool names from search_tools.")
                    changed = bool(set(names) - loaded)
                    loaded.update(names)
                    data = {"available": list(dict.fromkeys(names))}
                else:
                    reply = forward({"name": name, "arguments": arguments})
                    if "error" in reply:
                        raise ValueError(reply["error"])
                    data = reply["data"]
                image = data.pop("imageBase64", None) if name in ("preview_recording_window", "preview_codex_recording_window") else None
                content = [{"type": "text", "text": json.dumps(data, ensure_ascii=False)}]
                if image:
                    content.append({"type": "image", "data": image, "mimeType": "image/png"})
                result = {"content": content, "isError": False}
                if negotiated != "2024-11-05":
                    result["structuredContent"] = data
            except (OSError, ValueError, KeyError) as error:
                result = {"content": [{"type": "text", "text": str(error)}], "isError": True}
            send(request_id, result=result)
            if changed:
                print(json.dumps({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"}), flush=True)
        else:
            send(request_id, error={"code": -32601, "message": "Method not found"})


if __name__ == "__main__":
    if len(sys.argv) in (3, 4) and sys.argv[1] == "--call":
        try:
            name = sys.argv[2]
            if name not in known_tools:
                raise ValueError(f"未知工具 {name}")
            arguments = json.loads(sys.argv[3]) if len(sys.argv) == 4 else {}
            result = forward({"name": name, "arguments": arguments})
            print(json.dumps(result, ensure_ascii=False))
            sys.exit(1 if "error" in result else 0)
        except (OSError, ValueError) as error:
            print(json.dumps({"error": str(error)}, ensure_ascii=False))
            sys.exit(1)
    else:
        run(all_tools="--all-tools" in sys.argv[1:])
