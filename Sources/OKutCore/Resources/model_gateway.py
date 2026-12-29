"""The outbound model interface used by every OKut generation worker."""
import asyncio
import base64
import contextlib
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile

from stream_usage import LiveUsage, read_response

# Change the provider/model routing here. Task permissions are independent of model choice.
CHAT_KEY = os.environ.pop("OKUT_PROVIDER_KEY", None)
DEFAULT_MODEL = "gpt-6.2-sol"
# Set a single override to switch every feature, including speech and recording.
MODEL_OVERRIDE = os.environ.get("OKUT_MODEL")
PROFILES = {
    "speech": ("gpt-6.1-terra", "high", "read-only"),
    "chat": (DEFAULT_MODEL, "xhigh", "read-only"),
    "chatTasks": (DEFAULT_MODEL, "low", "read-only"),
    "footage": (DEFAULT_MODEL, "high", "read-only"),
    "video": (DEFAULT_MODEL, "xhigh", "danger-full-access" if os.environ.get("OKUT_VIDEO_FULL_ACCESS") == "1" else "workspace-write"),
    "videoTask": (DEFAULT_MODEL, "xhigh", "workspace-write"),
    "recording": (None, None, "read-only"),
}


def codex_binary():
    if os.name == "nt":
        # Prefer the native CLI, including npm's platform-specific dependency.
        for folder in os.get_exec_path():
            if not Path(folder).is_absolute():
                continue
            direct = Path(folder, "codex.exe")
            if direct.is_file():
                return str(direct)
            npm = Path(folder, "node_modules", "@openai", "codex", "node_modules", "@openai")
            for binary in npm.glob("codex-win32-*/vendor/*-pc-windows-msvc/codex/codex.exe"):
                if binary.is_file():
                    return str(binary)
        raise ValueError("未找到本机 codex.exe，请将安装目录加入 PATH。")
    for path in ("/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                 "/Applications/Codex.app/Contents/Resources/codex", shutil.which("codex"),
                 "/opt/homebrew/bin/codex", "/usr/local/bin/codex"):
        if path and os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    raise ValueError("未找到本机 Codex，请安装并登录后重试。")


async def request_model(task, prompt, directory, *, schema=None, reply=None, images=(), env=None,
                        configuration=(), on_event=None, on_start=None):
    document = (env or os.environ).get("OKUT_AI_DOCUMENT")
    if document and task not in ("footage", "chatTasks"):
        from project_context import handoff
        context, previews = await asyncio.get_running_loop().run_in_executor(None, handoff, document, task, prompt)
        prompt = context + "\n\n当前任务\n" + prompt
        images = [*images, *previews]
    model, effort, sandbox = PROFILES[task]
    model = MODEL_OVERRIDE or model
    if on_event is report_chat_usage or (task == "speech" and on_event is not None):
        from live_codex import run
        session_env = dict(os.environ if env is None else env)
        if CHAT_KEY:
            session_env["OKUT_PROVIDER_KEY"] = CHAT_KEY
        return await run(codex_binary(), task, prompt, directory, session_env.get("OKUT_CHAT_MODEL") or model,
                         effort, sandbox, schema, reply, images, session_env, on_event)
    args = [codex_binary(), "--no-daemon", "-a", "never", "exec", "--ephemeral", "--ignore-user-config",
            "--disable", "hooks", "--disable", "plugins", "-c", 'web_search="disabled"',
            "--sandbox", sandbox, "--skip-git-repo-check", "--color", "never"]
    if model:
        args += ["-m", model]
    if effort:
        args += ["-c", f'model_reasoning_effort="{effort}"']
    if sandbox == "read-only":
        args += ["--disable", "shell_tool", "--disable", "unified_exec", "--ignore-rules"]
    if schema:
        args += ["--output-schema", str(schema)]
    if reply:
        args += ["-o", str(reply)]
    for value in configuration:
        args += ["-c", value]
    for image in images:
        args += ["--image", str(image)]
    if on_event:
        args.append("--json")
    with tempfile.TemporaryFile() as errors:
        proc = await asyncio.create_subprocess_exec(*args, "-", cwd=directory, env=env, stdin=asyncio.subprocess.PIPE,
                    stdout=asyncio.subprocess.PIPE if on_event else asyncio.subprocess.DEVNULL,
                    stderr=errors, limit=4 * 1024 * 1024, start_new_session=os.name != "nt")
        async def exchange():
            if not on_event:
                await proc.communicate(prompt.encode())
                return
            proc.stdin.write(prompt.encode())
            await proc.stdin.drain()
            proc.stdin.close()
            async for line in proc.stdout:
                try:
                    event = json.loads(line)
                except ValueError:
                    continue
                on_event(event)
            await proc.wait()
        try:
            if on_start:
                on_start(proc.pid)
            await asyncio.wait_for(exchange(), timeout=2700 if task.startswith("video") else 1200)
            if proc.returncode:
                errors.seek(max(0, errors.seek(0, os.SEEK_END) - 8000))
                lines = errors.read().decode(errors="replace").splitlines()
                detail = next((s for s in reversed(lines) if "error" in s.lower()), "")
                raise ValueError("Codex 请求失败，请检查登录、网络及模型权限。" + detail[:300])
        except asyncio.TimeoutError:
            raise ValueError("Codex 请求超时，请重试。")
        finally:
            if proc.returncode is None:
                with contextlib.suppress(ProcessLookupError):
                    proc.terminate() if os.name == "nt" else os.killpg(proc.pid, signal.SIGTERM)
                try:
                    await asyncio.wait_for(proc.wait(), 3)
                except asyncio.TimeoutError:
                    with contextlib.suppress(ProcessLookupError):
                        proc.kill() if os.name == "nt" else os.killpg(proc.pid, signal.SIGKILL)
                    await proc.wait()


def usage_line(event):
    if event.get("type") == "usage.estimate":
        return "chat-live:" + str(event["tokens"])
    if event.get("type") != "turn.completed":
        return
    usage = event.get("usage") or {}
    counts = {"input": usage.get("input_tokens"), "output": usage.get("output_tokens"),
              "cached": usage.get("cached_input_tokens", 0)}
    if all(type(n) is int and n >= 0 for n in counts.values()) and counts["cached"] <= counts["input"]:
        return "chat-usage:" + json.dumps(counts)


def report_chat_usage(event):
    line = usage_line(event)
    if line:
        print(line, flush=True)


async def cloud_structured_request(task, prompt, schema, on_event, folder, images=()):
    provider = os.environ["OKUT_CHAT_PROVIDER"]
    endpoints = {"openai": "https://api.openai.com/v1", "deepseek": "https://api.deepseek.com",
                 "custom": os.environ.get("OKUT_CHAT_BASE", "")}
    base = endpoints.get(provider)
    model = os.environ.get("OKUT_CHAT_MODEL")
    if not base or not model or not CHAT_KEY or any(ord(c) < 32 or ord(c) == 127 for c in CHAT_KEY):
        raise ValueError("请在模型设置中检查服务地址、模型 ID 和 API Key。")

    document = os.environ.get("OKUT_AI_DOCUMENT")
    if document and task not in ("footage", "chatTasks"):
        from project_context import handoff
        context, previews = await asyncio.to_thread(handoff, document, task, prompt)
        images = [*images, *previews]
        prompt = context + "\n\n当前任务\n" + prompt
    content = [{"type": "input_text", "text": prompt}]
    if not (provider == "deepseek" and model == "deepseek-v4-pro"):
        for image in images:
            path = Path(image)
            mime = "image/png" if path.suffix.lower() == ".png" else "image/jpeg"
            data = base64.b64encode(path.read_bytes()).decode("ascii")
            content.append({"type": "input_image", "image_url": f"data:{mime};base64,{data}"})
    body = {"model": model, "store": False, "input": [{"role": "user", "content": content}],
            "text": {"format": {"type": "json_schema", "name": "okut_" + task, "schema": schema, "strict": True}}}
    source = folder / "request.json"
    meter = LiveUsage(on_event)
    if on_event:
        body["stream"] = True
    header = ("Content-Type: application/json\nAuthorization: Bearer " + CHAT_KEY + "\n").encode()
    try:
        meter.text(prompt)
        while True:
            source.write_text(json.dumps(body, ensure_ascii=False))
            proc = await asyncio.create_subprocess_exec(
                "curl.exe" if os.name == "nt" else "/usr/bin/curl", "-q", "--silent", "--no-buffer", "--globoff", "--max-time", "1200",
                "--max-filesize", "16000000", "--header", "@-", "--data-binary", "@" + str(source),
                "--write-out", "\nOKUT-HTTP:%{http_code}\n", base.rstrip("/") + "/responses",
                stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
                limit=16_000_256)
            try:
                proc.stdin.write(header)
                await proc.stdin.drain()
                proc.stdin.close()
                status, response, streamed = await read_response(proc.stdout, meter)
                await proc.wait()
            finally:
                if proc.returncode is None:
                    with contextlib.suppress(ProcessLookupError):
                        proc.kill()
                    await proc.wait()
            if proc.returncode:
                raise ValueError("云端模型连接失败，请检查网络或服务地址。")
            if status.startswith("2"):
                break
            # A provider may explicitly reject streaming before accepting the request.
            error = str(response.get("error", "") if isinstance(response, dict) else "").lower()
            if body.get("stream") and status in ("400", "422") and "stream" in error and any(
                    s in error for s in ("unsupported", "not support", "unknown", "unrecognized", "not permitted", "不支持")):
                del body["stream"]
                continue
            raise ValueError("云端模型请求失败（HTTP " + status + "），请检查 API Key、模型和账户额度。")
        if not isinstance(response, dict) or response.get("status") != "completed":
            raise ValueError("云端模型未完成这次请求。")
    except BaseException:
        meter.reset()
        raise
    usage = response.get("usage") or {}
    if on_event and usage:
        on_event({"type": "turn.completed", "usage": {
            "input_tokens": usage.get("input_tokens"), "output_tokens": usage.get("output_tokens"),
            "cached_input_tokens": (usage.get("input_tokens_details") or {}).get("cached_tokens", 0)}})
    meter.reset()
    answer = "".join(part.get("text", "") for item in response.get("output", []) if item.get("type") == "message"
                     for part in item.get("content", []) if part.get("type") == "output_text")
    answer = answer or streamed
    if not answer.strip():
        raise ValueError("云端模型没有返回结果。")
    return json.loads(answer)


async def structured_request(task, prompt, schema, *, on_event=None, images=()):
    with tempfile.TemporaryDirectory(prefix="OKut-model-") as folder:
        root = Path(folder)
        if os.environ.get("OKUT_CHAT_PROVIDER", "local") != "local":
            return await cloud_structured_request(task, prompt, schema, on_event, root, images)
        spec, reply = root / "schema.json", root / "result.json"
        spec.write_text(json.dumps(schema))
        await request_model(task, prompt, root, schema=spec, reply=reply, on_event=on_event, images=images)
        if reply.is_symlink() or not reply.is_file() or reply.stat().st_size > 4_000_000:
            raise ValueError("模型没有返回可读的结果。")
        return json.loads(reply.read_text())


if __name__ == "__main__":
    try:
        binary = codex_binary()
        if sys.argv[1:] == ["--check-local"]:
            result = subprocess.run([binary, "login", "status"], capture_output=True, timeout=12)
            if result.returncode:
                raise ValueError("请先在本机 Codex 完成登录，再点击连接。")
        else:
            print(binary)
    except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
        print(str(exc), flush=True)
        sys.exit(1)
