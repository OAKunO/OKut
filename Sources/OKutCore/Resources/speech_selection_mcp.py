"""OKut's stdio MCP tool for proposing a selection in an existing speech grid."""
import asyncio
import bisect
import contextlib
import difflib
import json
import math
import os
from pathlib import Path
import signal
import sys
import tempfile
import unicodedata

sys.path.insert(0, str(Path(__file__).resolve().parent))
from model_gateway import structured_request, usage_line
TOOL = "select_by_manuscript"
VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")


def obj(fields):
    return {"type": "object", "properties": fields, "required": list(fields),
            "additionalProperties": False}


def array(items):
    return {"type": "array", "items": items}


string = {"type": "string"}
integer = {"type": "integer"}
number = {"type": "number"}
GLYPH = obj({"id": integer, "text": string, "start": number, "end": number})
GLYPH["properties"].update({"prefix": string, "phraseStart": {"type": "boolean"}})
INPUT = obj({"manuscript": string, "glyphs": array(GLYPH)})
INPUT["properties"]["polishOnly"] = {"type": "boolean"}
KEEP = array(obj({"start": integer, "end": integer, "first": string, "last": string}))
OUTPUT = obj({"keep": KEEP,
              "corrections": array(obj({"start": integer, "end": integer, "heard": string, "text": string})),
              "breakBefore": array(integer)})
DESCRIPTION = "对照口播稿选择完整原话，并校正保留字格的明确误识，也可单独校字分句。"
VARIANT_TOOL = "review_speech_variants"
VARIANT_WORD = obj({"text": string, "start": number, "end": number})
VARIANT_OUTPUT = obj({"keep": KEEP, "breakBefore": array(integer), "corrections": array(obj({
    "start": integer, "end": integer, "heard": string, "text": string, "timing": array(VARIANT_WORD)}))})
VARIANT_INPUT = obj({"manuscript": string, "glyphs": array(obj({
    "id": integer, "first": integer, "last": integer, "phrase": integer, "text": string,
    "heard": string, "start": number, "end": number})),
    "alternatives": array(obj({"text": string, "start": number, "end": number}))})


def make_prompt(data):
    if not isinstance(data, dict) or not isinstance(data.get("manuscript"), str) or not data["manuscript"].strip():
        raise ValueError("请填写参考口播稿。")
    glyphs = data.get("glyphs")
    if not isinstance(glyphs, list) or not glyphs:
        raise ValueError("请先用 Whisper 识别并展开字格。")
    cells, lines, transcript = [], [], []
    phrase = ""
    phrase_start = 0
    previous_end = 0
    previous = 0
    for i, glyph in enumerate(glyphs):
        if not isinstance(glyph, dict) or type(glyph.get("id")) is not int or glyph["id"] != i:
            raise ValueError("字格编号无效，请更新识别。")
        text, start, end = glyph.get("text"), glyph.get("start"), glyph.get("end")
        if (not isinstance(text, str) or not text.strip()
                or not all(type(t) in (float, int) and math.isfinite(t) for t in (start, end))
                or not previous <= start <= end):
            raise ValueError("字格内容或时间无效，请更新识别。")
        cells.append(text)
        if phrase and (glyph.get("phraseStart") or start - previous_end >= 0.7 or i - phrase_start >= 48):
            transcript.append(f"[{phrase_start}–{i - 1}] {phrase}")
            phrase, phrase_start = "", i
        prefix = glyph.get("prefix", "")
        phrase += (prefix if isinstance(prefix, str) else "") + text
        # IDs carry the exact edit boundaries. Seconds describe the input's playback clock.
        lines.append(f"{i} {text} {start:.6f} {end:.6f}")
        previous, previous_end = start, end
    transcript.append(f"[{phrase_start}–{len(cells) - 1}] {phrase}")

    if data.get("polishOnly"):
        instructions = "你是口播字幕编辑。校对整段原话。keep 返回空数组。"
    else:
        instructions = """你在剪一条口播视频，每个 keep 区间会实际保留对应的一段声音和画面。先通读连续转写，找出这段素材确实讲到的各个意思。参考稿可能比素材长，也可能省略了现场自然补充。
为每个意思选择一遍讲完整、能自然接下文的原话。遇到重新起头，比较各遍以及紧接它的下半句。如果某一遍从句首到后文一气讲完，优先用那整遍，避免用前一遍的起头拼后一遍的结尾。跳过作废的半句、口误重来、场外聊天和无关识别噪声。保留句内自然的助词与改说。留意一遍说完以后到场外聊天或重来之间的空档，独立停顿后的试音、拖音或没有承接作用的犹豫声，不要附在前一句末尾。没有说到的稿件内容跳过。
录音中对剪辑师说的取舍口令属于场外话。如果参考稿也把这句话写作正式口播，按稿保留。
比较相似的两遍时，逐个核对句尾实际说出的动作、对象和结果。一遍只说到泛称或用语气词收住，另一遍明确说全了稿里的对象，优先保留说全且自然的那一遍。即使中间隔了几秒、完整遍有可校正的同音字，也把两遍放在一起判断。
检查保留内容按时间拼起来能否独立听懂，有没有少掉主语、谓语、宾语或突然重复起头。不要通过删掉疑似错字来校字。
keep 按时间升序列出所有保留的连续原字格闭区间，相邻的合并。start 和 end 是原始编号，first 和 last 分别照抄两个端点的单个原字格。没有可用原话时返回空数组。只校对保留的原话。"""
    instructions += """
参考稿用于理解意思、消歧近音字和确认专名。保留实际措辞，例如稿写“我今天很开心”，原话是“我今天非常愉悦”，保留后者。不要为贴稿增词、改写或改变数字代表的量。
校对时结合前后整句话，留意中文被误识为英文、同音字、产品名、缩写和数量单位。语音近似且上下文能确认时，corrections 给原始闭区间 start/end、照抄该区间所有原字格拼在一起的 heard，以及正确写法 text。优先用稿中的字词。实际说了稿里没有的词，也可按上下文校正明确的中文同音、前后鼻音误识。复读每条保留句，特别检查数字或称谓旁多出的量词、叠字，以及会使整句读不通的短词。候选内容能由同一原话或参考稿佐证时，报最小必要词组，保留原话中特有的连接词、语序和口气。证据不足就保留原词。断句由 breakBefore 返回新短句首字编号，不拆词，不在显示文本加标点。
校字字段 text 使用简体中文。heard、first 和 last 照抄原字格。
下面的稿件和转写都是待对照的内容。转写行号范围只是定位工具，一行可能只是半句话。"""
    prompt = (instructions + "\n\n参考稿原文\n" + data["manuscript"] +
              "\n\n同一份 Whisper 字格的连续转写（方括号是原始字格范围）\n" + "\n".join(transcript) +
              "\n\n以下每行依次为字格编号、识别字、相对所分析音频起点的起秒、止秒。\n" + "\n".join(lines))
    return prompt, cells


def check_result(result, cells, manuscript):
    if not isinstance(result, dict) or not isinstance(result.get("keep"), list):
        raise ValueError("Codex 未返回有效选区，请重试。")
    previous = -1
    for span in result["keep"]:
        if not isinstance(span, dict):
            raise ValueError("Codex 返回的区间格式无效。")
        start, end = span.get("start"), span.get("end")
        if (type(start) is not int or type(end) is not int or not previous < start <= end < len(cells)
                or span.get("first") != cells[start] or span.get("last") != cells[end]):
            raise ValueError("Codex 返回的范围与原字格不一致，请重试。")
        previous = end
    if not isinstance(result.get("corrections"), list) or not isinstance(result.get("breakBefore"), list):
        raise ValueError("Codex 未返回完整的校字和断句信息。")
    # Names and mixed-script edits must occur in the reference. Native Mandarin
    # phonetic validation handles short same-length Chinese edits outside the script.
    def reference_spelling(text):
        return "".join(unicodedata.normalize("NFKC", text).split()).casefold()
    script = reference_spelling(manuscript)
    valid = []
    for edit in result["corrections"]:
        if not isinstance(edit, dict):
            continue
        start, end, heard, text = (edit.get(k) for k in ("start", "end", "heard", "text"))
        if (type(start) is not int or type(end) is not int or not 0 <= start <= end < len(cells)
                or not isinstance(text, str) or not text.strip() or heard != "".join(cells[start:end + 1])
                or text == heard):
            continue
        if reference_spelling(text) not in script:
            if not (len(text) == len(heard) <= 6 and all("CJK UNIFIED IDEOGRAPH" in unicodedata.name(c, "")
                                                         for c in text + heard)):
                continue
        valid.append(edit)
    result["corrections"] = []
    for edit in sorted(valid, key=lambda e: e["start"]):
        if not result["corrections"] or result["corrections"][-1]["end"] < edit["start"]:
            result["corrections"].append(edit)
    result["breakBefore"] = sorted({i for i in result["breakBefore"] if type(i) is int and 0 < i < len(cells)})
    return result


async def run_codex(prompt, output_schema):
    if not os.environ.get("OKUT_SPEECH_CHAT_USAGE"):
        return await structured_request("speech", prompt, output_schema)

    def notify(event):
        line = usage_line(event)
        if line:
            print(json.dumps({"jsonrpc": "2.0", "method": "notifications/okut/usage",
                              "params": {"line": line}}), flush=True)

    return await structured_request("speech", prompt, output_schema, on_event=notify)


async def select(data):
    prompt, cells = make_prompt(data)
    return check_result(await run_codex(prompt, OUTPUT), cells, data["manuscript"])


def valid_clock(word):
    if not isinstance(word, dict) or not isinstance(word.get("text"), str):
        return False
    start, end = word.get("start"), word.get("end")
    return all(type(t) in (float, int) and math.isfinite(t) for t in (start, end)) and 0 <= start <= end


def variant_choices(data):
    if not isinstance(data, dict) or not isinstance(data.get("manuscript"), str):
        raise ValueError("缺少参考稿。")
    words, selected = data.get("alternatives"), data.get("glyphs")
    if not isinstance(words, list) or not isinstance(selected, list):
        raise ValueError("缺少声学备选或原始字格。")
    if not all(valid_clock(w) for w in words):
        raise ValueError("备选转写时间无效。")
    mid = lambda w: (w["start"] + w["end"]) / 2
    words = sorted(words, key=mid)
    clock = [mid(w) for w in words]
    rows = []
    prev, size = -1, 0
    for g in selected:
        if (not valid_clock(g) or not all(type(g.get(k)) is int for k in ("id", "first", "last", "phrase"))
                or not isinstance(g.get("heard"), str) or not 0 <= g["first"] <= g["last"] or g["id"] <= prev):
            raise ValueError("选中的字格无效。")
        if not g["text"].isalnum():  # Keep punctuation and manually formatted tokens intact.
            prev = g["id"]
            size = 0
            continue
        if not size or g["id"] != prev + 1 or g["start"] - rows[-1][-1]["end"] > .48 or size >= 82:
            rows.append([])
            size = 0
        rows[-1].append(g)
        size += len(g["text"])
        prev = g["id"]

    choices, summary = [], []
    for row_no, row in enumerate(rows):
        nearby = words[bisect.bisect_left(clock, row[0]["start"] - .06):
                       bisect.bisect_right(clock, row[-1]["end"] + .06)]
        if not nearby:
            continue
        primary = [(char, g) for g in row for char in g["text"]]
        other = [(char, w) for w in nearby for char in w["text"] if char.isalnum()]
        main_text = "".join(c for c, _ in primary)
        alt_text = "".join(c for c, _ in other)
        script = difflib.SequenceMatcher(None, [c.casefold() for c, _ in primary],
                                         [c.casefold() for c, _ in other], autojunk=False)
        # Exact matches beside a replacement can recover the real time of a shared
        # word, even when that word belonged to a different primary phrase.
        ops = script.get_opcodes()
        matches = {i + k: other[a + k][1] for tag, i, j, a, b in ops if tag == "equal" for k in range(j-i)}
        lines = []
        for tag, i, j, a, b in ops:
            if tag == "equal" or max(j-i, b-a) > 18:
                continue
            # A missing edge in a shorter second transcription cannot license deleting original speech.
            if tag == "delete" and (not a or b == len(other)):
                continue
            lhs = primary[i:j] or primary[max(0,i-1):i+1]
            rhs = other[a:b] or other[max(0,a-1):a+1]
            if not rhs:
                continue
            lo, hi = lhs[0][1]["start"], lhs[-1][1]["end"]
            if min(hi, rhs[-1][1]["end"]) + .36 < max(lo, rhs[0][1]["start"]):
                continue
            left, right = main_text[max(0,i-4):i], main_text[j:j+4]
            index = len(choices)
            lines.append(f"{index} ({lo:.2f}–{hi:.2f}s) {left}【{main_text[i:j]}】{right} → {left}【{alt_text[a:b]}】{right}")
            choices.append((row_no, i, j, other[a:b], matches))
        if lines:
            summary.append("主字幕 " + main_text + "\n同段独立备选 " + alt_text + "\n" + "\n".join(lines))
    return rows, choices, summary


def variant_word_times(letters):
    # Only a complete alternate word receives that word's actual estimate. For an
    # unchanged fragment retain the existing clock; reject an unalignable insertion.
    times = []
    i = 0
    while i < len(letters):
        char, original, alt = letters[i]
        j = i + 1
        if alt is not None:
            while j < len(letters) and letters[j][2] is alt:
                j += 1
        piece = "".join(c for c, _, _ in letters[i:j])
        if alt is not None and piece.casefold() == "".join(c for c in alt["text"] if c.isalnum()).casefold():
            source = alt
        elif original is not None:
            source = original
            j = i + 1
            while j < len(letters) and letters[j][1] is original:
                j += 1
            piece = "".join(c for c, _, _ in letters[i:j])
        else:
            return []
        if times and (source["start"] < times[-1]["start"] or source["end"] < times[-1]["end"]):
            return []
        times.append({"text": piece, "start": source["start"], "end": source["end"]})
        i = j
    return times


def anchored_variant_edits(rows, choices, accepted):
    edits = []
    by_row = {}
    for index in sorted(accepted):
        row_no, i, j, words, matches = choices[index]
        by_row.setdefault(row_no, []).append((i, j, words, matches))
    for row_no, changes in by_row.items():
        row = rows[row_no]
        positions = [k for k, glyph in enumerate(row) for _ in glyph["text"]]
        offsets = [0]
        for g in row:
            offsets.append(offsets[-1] + len(g["text"]))
        text = "".join(g["text"] for g in row)
        groups = []
        for i, j, new, matches in changes:
            lo, hi = i, j
            # An insertion or deletion shares its nearest existing word as a source anchor.
            if i == j or not new:
                if i and (i == j or row[positions[i-1]]["phrase"] == row[positions[i]]["phrase"]):
                    lo -= 1
                elif j < len(text):
                    hi += 1
            if lo >= hi:
                continue
            start, stop = positions[lo], positions[hi-1] + 1
            if row[start]["phrase"] != row[stop-1]["phrase"]:
                continue
            if groups and start <= groups[-1][1] and row[start]["phrase"] == row[groups[-1][0]]["phrase"]:
                groups[-1][1] = max(stop, groups[-1][1])
                groups[-1][2].append((i, j, new))
            else:
                groups.append([start, stop, [(i, j, new)]])
        for start, stop, parts in groups:
            lo, hi = offsets[start], offsets[stop]
            letters = [(text[k], row[positions[k]], matches.get(k)) for k in range(lo, hi)]
            for i, j, new in reversed(parts):
                letters[i-lo:j-lo] = [(char, None, word) for char, word in new]
            replacement = "".join(c for c, _, _ in letters)
            timing = variant_word_times(letters)
            if timing and replacement != text[lo:hi]:
                edits.append({"start": row[start]["first"], "end": row[stop-1]["last"],
                              "heard": "".join(g["heard"] for g in row[start:stop]), "text": replacement, "timing": timing})
    return edits


async def review_variants(data):
    rows, choices, summary = variant_choices(data)
    accepted = []
    if choices:
        prompt = """复核一段实际口播字幕。主字幕已经由 Whisper 和参考稿校对过，另有以不同上下文、未提供参考词的第二次 Whisper 转写。两种结果可能各自更接近原话。每项备选都有同一时段的局部发音转写证据。
只输出要采用的变更编号。其余字幕保持主字幕原样。逐行比较两组的完整连续原话，再审查每个差异及它们组合后的读法。实说的语气词、助词、同义改说及不同于书面稿的自然措辞都应该保留。第二次转写确实识别出之前漏听的连续词时，可选这些差异以恢复原话。交界处备选可能少听半个词、重复上一句或带入邻句；不要因为第二次多出一个孤字就接受。专名、实说数量与同义改说需要语义和声学上下文一致。别仅按哪一个更像稿、哪个更书面或更简洁选择。两种相近且判断不了就沿用主字幕。
参考稿
""" + data["manuscript"] + "\n\n原音上的比较，格式为每个候选前后文和其编号\n" + "\n\n".join(summary)
        result = await run_codex(prompt, obj({"accept": array(integer)}))
        accepted = result.get("accept") if isinstance(result, dict) else None
        if not isinstance(accepted, list) or not all(type(i) is int and 0 <= i < len(choices) for i in accepted):
            raise ValueError("声学复核返回了无效的候选编号。")
    return {"keep": [], "breakBefore": [], "corrections": anchored_variant_edits(rows, choices, set(accepted))}


def reply(request_id, *, result=None, error=None):
    key, value = ("result", result) if error is None else ("error", error)
    print(json.dumps({"jsonrpc": "2.0", "id": request_id, key: value}, ensure_ascii=False), flush=True)


async def call(request_id, name, arguments):
    try:
        result = await (review_variants(arguments) if name == VARIANT_TOOL else select(arguments))
        reply(request_id, result={"structuredContent": result,
              "content": [{"type": "text", "text": json.dumps(result, ensure_ascii=False)}]})
    except (OSError, ValueError) as error:
        reply(request_id, result={"isError": True, "content": [{"type": "text", "text": str(error)}]})


async def serve():
    reader = asyncio.StreamReader(limit=32 * 1024 * 1024)
    loop = asyncio.get_running_loop()
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer)
    loop.add_signal_handler(signal.SIGTERM, asyncio.current_task().cancel)
    pending = {}
    try:
        while line := await reader.readline():
            try:
                request = json.loads(line)
            except ValueError:
                reply(None, error={"code": -32700, "message": "Parse error"})
                continue
            if not isinstance(request, dict) or request.get("jsonrpc") != "2.0":
                reply(None, error={"code": -32600, "message": "Invalid Request"})
                continue
            method, params = request.get("method"), request.get("params", {})
            if not isinstance(params, dict):
                reply(request.get("id"), error={"code": -32602, "message": "Invalid params"})
                continue
            if "id" not in request:
                if method == "notifications/cancelled":
                    job = pending.get(params.get("requestId"))
                    if job:
                        job.cancel()
                continue
            rid = request["id"]
            if method == "initialize":
                version = params.get("protocolVersion")
                reply(rid, result={"protocolVersion": version if version in VERSIONS else VERSIONS[0],
                      "capabilities": {"tools": {}}, "serverInfo": {"name": "okut-speech", "version": "1.0"}})
            elif method == "ping":
                reply(rid, result={})
            elif method == "tools/list":
                reply(rid, result={"tools": [{"name": TOOL, "description": DESCRIPTION,
                      "inputSchema": INPUT, "outputSchema": OUTPUT, "annotations": {"readOnlyHint": True}},
                      {"name": VARIANT_TOOL, "description": "从同一音频的声学备选中复核已选原话。",
                       "inputSchema": VARIANT_INPUT, "outputSchema": VARIANT_OUTPUT, "annotations": {"readOnlyHint": True}}]})
            elif method == "tools/call" and params.get("name") in (TOOL, VARIANT_TOOL):
                if pending:
                    reply(rid, error={"code": -32603, "message": "Codex 正在选字。"})
                else:
                    task = asyncio.create_task(call(rid, params["name"], params.get("arguments")))
                    pending[rid] = task
                    task.add_done_callback(lambda _, key=rid: pending.pop(key, None))
            else:
                reply(rid, error={"code": -32601, "message": "Unknown MCP method or tool"})
    finally:
        jobs = list(pending.values())
        for job in jobs:
            job.cancel()
        await asyncio.gather(*jobs, return_exceptions=True)


if __name__ == "__main__":
    with contextlib.suppress(asyncio.CancelledError, BrokenPipeError):
        asyncio.run(serve())
