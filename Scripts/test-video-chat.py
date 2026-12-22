"""Exercise the production planner at the model response boundary."""
import asyncio
import json
import os
from pathlib import Path
import sys
import tempfile
import textwrap
from uuid import uuid4
from unittest import TestCase, main
from unittest.mock import AsyncMock, MagicMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Sources/OKutCore/Resources'))
import video_chat
import live_codex
import model_gateway
from stream_usage import LiveUsage, read_response
from make_ai_video import read_job_brief
from project_context import conversation_from, handoff, local_target, planner_context, workspace


class MixedStoryboardTests(TestCase):
    def setUp(self):
        self.context = dict(hasSpeechEdit=True, clips=[dict(id="first", originalPrimaryVideo=True, start=0, end=399)],
                            conversation=[dict(text="前20帧用口播，后面自由发挥。")], fps=30)

    def plan(self, ranges, **extra):
        return dict(action="storyboard", message="安排插镜", shots=[
            dict(title="图示", prompt="让听众看懂图像变化", mode="picture", startFrame=a, endFrame=b) for a,b in ranges], **extra)

    def request(self, *responses):
        worker = AsyncMock(side_effect=responses)
        with patch.object(video_chat, "structured_request", worker):
            result = asyncio.run(video_chat.request_plan(self.context))
        return result, worker.await_count

    def test_existing_curve_command_uses_send_time_links_without_a_generation_request(self):
        ids = [str(uuid4()).upper() for _ in range(2)]
        self.context.update(supportsKeyframeCurves=True, linkedClips=[dict(id=i, kind="video") for i in ids],
                            conversation=[dict(text="关键帧全部设置成3次方缓入缓出")])
        plan, calls = self.request()
        self.assertEqual(calls, 0)
        self.assertEqual(plan["curveEdit"], dict(clipIDs=ids, channels=["all"], preset="cubicInOut"))
        self.context["conversation"][-1]["text"] = "为什么关键帧全部设置成3次方缓入缓出？"
        self.assertEqual(self.request(dict(action="reply", message="解释"))[0]["action"], "reply")
        self.context["conversation"][-1]["text"] = "只把第一段的位置缓动改成缓出"
        action = dict(action="setKeyframeCurves", curveEdit=dict(clipIDs=[ids[0]], channels=["position"], preset="easeOut"),
                      message="调整第一段的位置缓动")
        self.assertEqual(self.request(action)[0]["curveEdit"], action["curveEdit"])
        action["curveEdit"]["clipIDs"] = [str(uuid4())]
        with self.assertRaises(video_chat.InvalidPlan):
            video_chat.normalize(action, self.context)

    def test_synced_round_portrait_is_an_edit_without_a_generation_request(self):
        self.context.update(supportsTaskSequence=True, supportsCirclePortrait=True, linkedClips=[dict(id="camera")])
        for text, corner in [("把脑袋做圆形蒙版放在画面的左下角", "bottomLeft"),
                             ("同期口播头像裁成圆形放在右上角，不要做绿幕", "topRight"),
                             ("把同期口播的头像放到录屏左下角", "bottomLeft")]:
            self.context["conversation"] = [dict(text=text)]
            result, calls = self.request()
            self.assertEqual((result["action"], result["portraitCorner"], calls), ("circlePortrait", corner, 0))
        self.context["linkedClips"] = []
        self.assertEqual(self.request()[0]["action"], "reply")
        self.assertIsNone(video_chat.portrait_command("为什么把脑袋做圆形蒙版会失败？"))
        self.assertIsNone(video_chat.portrait_command("生成一个卡通圆形头像"))
        a,b = "把脑袋裁成圆形", "然后放到右下角"
        self.assertEqual(video_chat.task_requests(dict(requests=[a,b]), a+"，"+b, minimum=1), [a+"，"+b])

    def test_compound_requests_cover_every_clause_before_planning_any_edits(self):
        self.context.update(supportsTaskSequence=True, supportsKeyframeCurves=True)
        pairs = [("按口播做关键帧", "用模糊把多余的内容模糊掉"),
                 ("关键帧全部三次方缓入缓出一下", "搞个绿幕素材，就是当我说输入token高的离谱呀，用一个框框高亮一下输入两个部分"),
                 ("先查看素材库的录屏", "把挑好的片段剪到时间线")]
        for a, b in pairs:
            self.context["conversation"][-1]["text"] = a + "。然后" + b
            result, calls = self.request(dict(requests=[a]), dict(requests=[a, b]))
            self.assertEqual((result["action"], result["requests"], calls), ("sequence", [a, b], 2))
        self.context["conversation"][-1]["text"] = "录屏里的提示词是「先打开浏览器，然后登录」是什么意思？"
        command = self.context["conversation"][-1]["text"]
        self.assertEqual(self.request(dict(requests=[command]), dict(action="reply", message="解释原意"))[0]["action"], "reply")

    def test_a_shots_existing_camera_and_accompanying_sound_stay_with_the_edit(self):
        parts = ["给第一个链接的价格页做局部模糊，", "沿用片段原有运镜。",
                 "然后给第二个链接做绿幕高亮，圈住两行输入，", "配一次库内轻提示音并单独上音轨。"]
        self.context.update(supportsTaskSequence=True, conversation=[dict(text="".join(parts))])
        result, calls = self.request(dict(requests=parts))
        self.assertEqual((calls, result["requests"]), (1, ["".join(parts[:2]), "".join(parts[2:])]))

    def test_step_stays_scoped_and_region_cannot_target_an_unlinked_video(self):
        clip = str(uuid4()).upper()
        q = "用模糊把多余的内容模糊掉"
        self.context.update(supportsTaskSequence=True, currentTask=dict(original="先运镜，然后" + q),
                            conversation=[dict(text=q)], clips=[dict(id=clip, sourceVideo=True, start=20, end=39)],
                            linkedClips=[dict(id=clip)], sourcePreviews=[dict(clipID=clip, file="preview.jpg", frame=22)])
        region = dict(clipID=clip, startFrame=22, endFrame=35, left=.2, top=.1, right=.6, bottom=.8, outside=True, strength=50)
        valid = dict(action="blurRegions", message="保留输入栏清晰。", regions=[region])
        for invalid in [dict(valid, regions=[dict(region, clipID=str(uuid4()))]), dict(valid, regions=[dict(region, endFrame=40)]),
                        dict(valid, regions=[dict(region, right=.1)]), dict(action="sequence", message="拆分", requests=[q, q])]:
            result, calls = self.request(invalid, valid)
            self.assertEqual((result["regions"], calls), ([region], 2))

        self.context.pop("sourcePreviews")
        reply, calls = self.request(valid, dict(action="reply", message="需要保留清晰的是哪一块？"))
        self.assertEqual((reply["action"], calls), ("reply", 2))

    def test_explanations_ignore_unused_edit_fields(self):
        for extra in [{}, {"segmentID":"", "mode":"", "shots":None}]:
            result,calls = self.request(dict(action="reply", message="原片还在主轨。", **extra))
            self.assertEqual((result["message"], result["mode"], result["shots"], calls), ("原片还在主轨。","picture",[],1))

    def test_green_screen_shortcut_keeps_the_selected_original_and_linked_audio(self):
        self.context.update(conversation=[dict(text="绿幕素材")], linkedClips=[
            dict(kind="video", id="original", startFrame=787, endFrame=877),
            dict(kind="audio", id="sound", startFrame=787, endFrame=877)])
        expected = dict(action="create", mode="greenScreen", startFrame=787, endFrame=877)
        creative = dict(**expected, message="让小机器人抬起头。", prompt="让小机器人跟着提问做出反应。")
        for response in [dict(action="reply", message="要叠贴纸，还是替换原片？"),
                         dict(creative, mode="picture"), dict(creative, startFrame=0), creative]:
            plan, calls = self.request(response)
            self.assertEqual({k: plan[k] for k in expected}, expected)
            self.assertEqual((plan["segmentID"], calls), (None, 1))
            if response == creative:
                self.assertEqual(plan["prompt"], creative["prompt"])
                self.assertEqual(plan["message"], creative["message"])

        reply = dict(action="reply", message="解释这个选项。")
        for text in ["绿幕素材？", "绿幕素材是什么意思", "在素材库里找绿幕素材"]:
            self.context["conversation"][-1]["text"] = text
            self.assertEqual(self.request(reply)[0]["action"], "reply")
        self.context["conversation"][-1]["text"] = "绿幕素材"
        self.context["segments"] = [dict(id="original")]
        self.assertIsNone(video_chat.selected_overlay(self.context))
        self.context["segments"] = []
        self.context["linkedClips"][1]["endFrame"] += 30
        self.assertIsNone(video_chat.selected_overlay(self.context))

    def test_distribution_is_measured_without_changing_the_directors_choices(self):
        board = self.plan([(20,150),(151,399)])
        board["shots"][1]["mode"] = "greenScreen"
        result, calls = self.request(board)
        self.assertEqual((result["shots"], calls), (board["shots"], 1))
        self.assertIn("全幅 4.4 秒、绿幕叠加 8.3 秒", result["message"])

    def test_camera_request_repairs_refusals_and_edits_only_the_nine_linked_upper_clips(self):
        clips = [dict(id=str(uuid4()), kind="video", start=i*20, end=i*20+19,
                      sourceVideo=True, originalPrimaryVideo=False) for i in range(9)]
        primary = dict(id=str(uuid4()), kind="video", start=0, end=399, sourceVideo=True, originalPrimaryVideo=True)
        self.context.update(clips=[primary, *clips], linkedClips=clips, conversation=[dict(text="按文案做运镜")])
        zooms = [dict(clipID=c["id"], startFrame=c["start"], endFrame=c["end"], fromPercent=116, toPercent=142,
                      fromPosition=dict(x=0, y=72), toPosition=dict(x=40, y=110)) for c in clips]
        valid = self.plan([], sourceZooms=zooms)
        for wrong in (dict(action="reply", message="只能编辑主轨。"), self.plan([], sourceZooms=zooms[:1]),
                      self.plan([], sourceZooms=[dict(zooms[0], clipID=primary["id"]), *zooms[1:]])):
            result, calls = self.request(wrong, valid)
            self.assertEqual((result["sourceZooms"], calls), (zooms, 2))
        self.context["conversation"][-1]["text"] = "可以按文案做运镜吗？"
        self.assertEqual(self.request(dict(action="reply", message="可以。"))[0]["action"], "reply")

    def test_all_full_frame_and_single_shot_plans_are_supported(self):
        for ranges in [[(0,199),(200,399)], [(0,399)]]:
            board = self.plan(ranges)
            result, calls = self.request(board)
            self.assertEqual((result["shots"], calls), (board["shots"], 1))

    def test_invalid_timing_is_repaired_before_dispatch(self):
        valid = self.plan([(30,49),(90,109)])
        result, calls = self.request(self.plan([(40,20)]), valid)
        self.assertEqual((result["shots"],calls), (valid["shots"],2))

    def test_fresh_context_excludes_late_receipts_and_fails_closed_on_missing_anchor(self):
        history = [dict(id="a", role="user", requestID="a"), dict(id="b",role="user",requestID="b"),
                   dict(id="x",role="assistant",requestID="a"), dict(id="y",role="assistant",requestID="b")]
        self.assertEqual(conversation_from(history, "b"), [history[1],history[3]])
        self.assertEqual(conversation_from(history, "missing"), [])
        self.assertEqual(conversation_from(history, None), history)

class ContextDeliveryTests(TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        previous = Path.cwd()
        self.addCleanup(os.chdir, previous)
        os.chdir(tmp.name)
        self.document = Path.cwd() / "OKut.json"
        self.script = "开头。" + "测试完整稿件的中间内容。" * 700 + "最后一个镜头保留真人。"
        self.shots = [dict(id=f"00000000-0000-4000-8000-{i:012}", title=f"镜头{i}",
                           start=i*40, end=i*40+39, prompt=f"制作目标{i}") for i in range(1, 10)]
        self.target = self.shots[1]
        order = [self.shots[2], self.target, self.shots[0]] + self.shots[3:]
        self.turn = dict(conversation=[dict(id="board", text="分镜完成", role="assistant", shots=order),
                                       dict(id="request", text="把第二镜背景换成蓝色", role="user")],
                         segments=self.shots[::-1], referenceManuscript=self.script,
                         clips=[dict(id="字幕"+str(i), kind="text", start=i*40, end=i*40+39,
                                     label=f"原字幕{i}") for i in range(1, 10)],
                         speech=[dict(start=80, end=119, text="第二镜口播")], linkedClips=[])
        root = workspace(self.document)
        root.mkdir()
        entries = []
        assets = {}
        for shot in self.shots:
            uid = shot["id"]
            note = Path("生成素材") / uid / "制作说明.md"
            (root / note).parent.mkdir(parents=True)
            (root / note).write_text(shot["title"] + "专属制作记录")
            assets[uid] = dict(handoff=str(note))
            entries.append(dict(id=uid, asset=uid, title=shot["title"], startFrame=shot["start"], endFrame=shot["end"]))
        (root / "上下文.json").write_text(json.dumps(dict(assets=assets)))
        self.document.write_text(json.dumps(dict(aiVideoSegments=entries, captionManuscript=self.script)))

    def cloud_prompt(self):
        captured = []
        async def transport(*argv, **kwargs):
            data = json.loads(Path(argv[argv.index("--data-binary") + 1][1:]).read_text())
            captured.append(data["input"][0]["content"][0]["text"])
            answer = json.dumps(dict(action="reply", message="完成检查"))
            result = dict(status="completed", output=[dict(type="message", content=[dict(type="output_text", text=answer)])])
            self.assertTrue(data["stream"])
            reader = asyncio.StreamReader()
            reader.feed_data(json.dumps(result).encode() + b"\nOKUT-HTTP:200\n")
            reader.feed_eof()
            return MagicMock(returncode=0, stdout=reader, wait=AsyncMock(), stdin=MagicMock(drain=AsyncMock()))
        with patch.dict(os.environ, OKUT_CHAT_PROVIDER="deepseek", OKUT_CHAT_MODEL="test", OKUT_AI_DOCUMENT=str(self.document)), \
                patch.object(model_gateway, "CHAT_KEY", "test"), patch.object(asyncio, "create_subprocess_exec", transport):
            Path("turn.json").write_text(json.dumps(self.turn))
            asyncio.run(video_chat.request_plan(self.turn))
        return captured[0]

    def test_single_shot_at_local_and_cloud_transport(self):
        cloud = self.cloud_prompt()
        captured = []
        async def transport(binary, task, prompt, directory, model, effort, sandbox, schema, reply, *rest):
            captured.append(prompt)
            reply.write_text(json.dumps(dict(action="reply", message="完成检查")))
        with patch.dict(os.environ, OKUT_CHAT_PROVIDER="local", OKUT_AI_DOCUMENT=str(self.document)), \
                patch.object(model_gateway, "codex_binary", return_value="test"), patch.object(live_codex, "run", transport):
            asyncio.run(video_chat.request_plan(self.turn))
        self.assertEqual(captured, [cloud])
        for text in ("镜头2专属制作记录", "第二镜口播", "原字幕2", self.target["id"], "把第二镜背景换成蓝色"):
            self.assertIn(text, cloud)
        for text in ("镜头1专属制作记录", "原字幕1", "制作目标3", "测试完整稿件"):
            self.assertNotIn(text, cloud)

    def test_whole_film_gets_complete_script_and_timeline(self):
        self.turn["conversation"][-1]["text"] = "按整篇口播做分镜"
        prompt = self.cloud_prompt()
        self.assertEqual(prompt.count(self.script), 1)
        for clip in self.turn["clips"]:
            self.assertIn(clip["label"], prompt)

    def test_multiple_or_missing_targets_and_cross_shot_task(self):
        self.turn["pinnedTarget"] = self.shots[0]["id"]
        self.assertIsNone(local_target(self.turn))
        del self.turn["pinnedTarget"]
        for text in ("把第二镜调成跟上一镜一样", "把第十镜换成绿色", "把第一镜和第二镜改暗"):
            self.turn["conversation"][-1]["text"] = text
            self.assertEqual(len(planner_context(self.turn)["segments"]), 9)
        self.turn["conversation"][-1]["text"] = "把选中的画面调亮"
        self.turn["linkedClips"] = [dict(id=s["id"]) for s in self.shots[:2]]
        self.assertIsNone(local_target(self.turn))

    def test_render_brief_keeps_scoped_speech_and_original_scene(self):
        Path("chat-request.txt").write_text("把第二镜背景换成蓝色")
        Path("scene.py").write_text("original source")
        words = [dict(text="最后一个镜头保留真人", startSeconds=3, endSeconds=4)]
        brief = dict(startFrame=80, endFrameInclusive=119, referenceManuscript=self.script,
                     revisionTarget=self.target["id"], speech=words)
        Path("brief.json").write_text(json.dumps(brief))
        reduced = read_job_brief(Path.cwd())
        self.assertEqual(reduced["referenceManuscript"], words[0]["text"])
        self.assertEqual(reduced["speech"], words)
        self.assertEqual(Path("scene.py").read_text(), "original source")
        prompt, _ = handoff(str(self.document), "video", "生成视频")
        self.assertIn("镜头2专属制作记录", prompt)
        self.assertNotIn("镜头1专属制作记录", prompt)
        Path("chat-request.txt").write_text("参考全片重做")
        Path("brief.json").write_text(json.dumps(brief))
        self.assertEqual(read_job_brief(Path.cwd())["referenceManuscript"], self.script)


class StreamingUsageTests(TestCase):
    def test_sse_updates_before_completion_and_reconciles(self):
        async def run():
            events = []
            reader = asyncio.StreamReader()
            meter = LiveUsage(events.append)
            waiting = asyncio.create_task(read_response(reader, meter))
            reader.feed_data(b': heartbeat\n\ndata: {"type":"response.output_text.delta","delta":"test"}\n\n')
            await asyncio.sleep(0)
            self.assertFalse(waiting.done())
            self.assertEqual(events, [{"type": "usage.estimate", "tokens": 1}])
            reader.feed_data(b'data: {"type":"response.completed","response":{"status":"completed"}}\n\ndata: [DONE]\n\nOKUT-HTTP:200\n')
            reader.feed_eof()
            self.assertEqual(await waiting, ("200", {"status": "completed"}, "test"))
        asyncio.run(run())

    def test_app_server_deltas_and_cumulative_receipts(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "app-server"
            binary.write_text("#!" + sys.executable + "\n" + textwrap.dedent('''                import json, sys, time
                def send(value):
                    print(json.dumps(value), flush=True)
                def event(method, **params):
                    send(dict(method=method, params=dict(threadId="test", **params)))
                for line in sys.stdin:
                    req = json.loads(line)
                    if "id" not in req:
                        continue
                    send(dict(id=req["id"], result={"thread": {"id": "test"}}))
                    if req["method"] == "turn/start":
                        time.sleep(0.12)
                        event("item/reasoning/textDelta", delta="writing response")
                        for n in (9, 9, 17):
                            event("thread/tokenUsage/updated", tokenUsage={"total":{"inputTokens":20, "cachedInputTokens":4, "outputTokens":n}})
                        event("item/completed", item={"type":"agentMessage", "text":"ok"})
                        event("turn/completed", turn={"status":"completed"})
            '''))
            binary.chmod(0o700)
            records = []
            asyncio.run(live_codex.run(str(binary), "chat", "test input", root, "test", "high", "read-only",
                                       None, root / "result", [], dict(os.environ, OKUT_CHAT_PROVIDER="local"), records.append))
            previews = [r["tokens"] for r in records if r["type"] == "usage.estimate"]
            receipts = [r["usage"] for r in records if r["type"] == "turn.completed"]
            self.assertGreater(previews[1], previews[0])
            self.assertEqual(previews[-1], 0)
            self.assertEqual([r["output_tokens"] for r in receipts], [9, 8])
            self.assertEqual(sum(r["input_tokens"] for r in receipts), 20)
            self.assertEqual((root / "result").read_text(), "ok")


if __name__ == "__main__":
    main()
