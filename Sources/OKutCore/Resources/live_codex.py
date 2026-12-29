"""A disposable Codex app-server session for one metered chat step."""
import asyncio
import contextlib
import json
import os
import signal
import tempfile

from stream_usage import LiveUsage


async def run(binary, task, prompt, directory, model, effort, sandbox, schema, reply, images, env, on_event):
    provider = env.get("OKUT_CHAT_PROVIDER", "local")
    config = {"web_search": "disabled", "mcp_servers": {}, "project_doc_max_bytes": 0,
              "features.plugins": False, "features.hooks": False, "features.apps": False,
              "features.memories": False, "features.goals": False, "features.multi_agent": False,
              "mcp_servers.node_repl.enabled": False}
    if sandbox == "read-only":
        config.update({"features.shell_tool": False, "features.unified_exec": False})
    if provider == "deepseek" and model == "deepseek-v4-pro":
        images = ()
        prompt += "\n当前模型支持文本输入。请依据制作说明、字幕、帧范围及已有源码工作；需要分析文件时可使用本机媒体工具获取数据。不要调用图像查看工具或声称看过附图。"
    provider_id = "openai"
    if provider != "local":
        endpoints = {"openai": "https://api.openai.com/v1", "deepseek": "https://api.deepseek.com"}
        if provider == "custom":
            endpoints["custom"] = env.get("OKUT_CHAT_BASE", "").rstrip("/")
        if not endpoints.get(provider) or not env.get("OKUT_PROVIDER_KEY"):
            raise ValueError("模型配置缺少有效的 API Key，请在设置中更新。")
        provider_id = "okut_api"
        config.update({"model_providers.okut_api.name": provider,
                       "model_providers.okut_api.base_url": endpoints[provider],
                       "model_providers.okut_api.wire_api": "responses",
                       "model_providers.okut_api.env_key": "OKUT_PROVIDER_KEY",
                       "shell_environment_policy.exclude": ["OKUT_PROVIDER_KEY"],
                       "features.code_mode": False})
        effort = "high"
    args = [binary, "--no-daemon", "app-server", "--stdio"]
    for key, value in config.items():
        args += ["-c", key + "=" + ("{}" if value == {} else json.dumps(value))]
    # Each invocation owns exactly one ephemeral thread. Its usage notifications are cumulative.
    meter = LiveUsage(on_event)
    previous = {"input_tokens": 0, "cached_input_tokens": 0, "output_tokens": 0}
    proc = await asyncio.create_subprocess_exec(*args, cwd=directory, env=env, stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL, limit=16*1024*1024,
                start_new_session=os.name != "nt")

    async def write(message):
        proc.stdin.write(json.dumps(message, ensure_ascii=False).encode() + b"\n")
        await proc.stdin.drain()

    async def receive():
        line = await proc.stdout.readline()
        if not line:
            raise ValueError("Codex 连接已关闭，请检查本机 Codex 及模型配置。")
        return json.loads(line)

    async def rpc(number, method, params):
        await write({"id": number, "method": method, "params": params})
        while True:
            item = await receive()
            if item.get("id") == number and "method" not in item:
                if "error" in item:
                    raise ValueError(str(item["error"].get("message", "Codex 请求失败"))[:450])
                return item["result"]
            await handle(item)

    async def handle(item):
        if "method" in item and "id" in item:
            await write({"id": item["id"], "error": {"code": -32601, "message": "Unsupported interactive request"}})
        params = item.get("params") or {}
        method = item.get("method")
        if method in ("item/agentMessage/delta", "item/reasoning/summaryTextDelta", "item/reasoning/textDelta", "item/plan/delta"):
            meter.text(params.get("delta"))
        elif method == "item/started":
            work = params.get("item") or {}
            if work.get("type") == "commandExecution":
                meter.text(work.get("command"))
            elif work.get("type") == "mcpToolCall":
                meter.text(json.dumps(work.get("arguments"), ensure_ascii=False))
        if method == "thread/tokenUsage/updated":
            counts = params["tokenUsage"]["total"]
            current = {k: counts[v] for k, v in (("input_tokens","inputTokens"),
                       ("cached_input_tokens","cachedInputTokens"),("output_tokens","outputTokens"))}
            delta = {k: current[k] - previous[k] for k in current}
            if all(n >= 0 for n in delta.values()) and any(delta.values()):
                on_event({"type": "turn.completed", "usage": delta})
                previous.update(current)
                meter.reset()

    async def session():
        await rpc(1, "initialize", {"clientInfo": {"name": "okut", "version": "1"},
                                    "capabilities": {"experimentalApi": True}})
        await write({"method": "initialized", "params": {}})
        t = await rpc(2, "thread/start", {"cwd": str(directory), "model": model, "modelProvider": provider_id,
                                         "approvalPolicy": "never", "sandbox": sandbox, "ephemeral": True})
        thread = t["thread"]["id"]
        content = [{"type": "text", "text": prompt}] + [{"type": "localImage", "path": str(i)} for i in images]
        params = {"threadId": thread, "input": content, "effort": effort}
        if schema:
            params["outputSchema"] = json.loads(schema.read_text())
        meter.text(prompt)
        await rpc(3, "turn/start", params)
        answer = ""
        while True:
            event = await receive()
            await handle(event)
            p = event.get("params") or {}
            if p.get("threadId") != thread:
                continue
            if event.get("method") == "item/completed":
                it = p["item"]
                if it["type"] == "agentMessage" and it.get("phase") != "commentary":
                    answer = it["text"]
            if event.get("method") == "turn/completed":
                turn = p["turn"]
                if turn["status"] != "completed":
                    raise ValueError((turn.get("error") or {}).get("message") or "模型请求未完成。")
                if not answer.strip():
                    raise ValueError("模型未返回最终回复。")
                if reply:
                    # A renderer can write into its work directory. Replace the path atomically.
                    with tempfile.NamedTemporaryFile(dir=reply.parent, delete=False) as f:
                        f.write(answer.encode())
                    os.replace(f.name, reply)
                return
    try:
        await asyncio.wait_for(session(), 2700 if task.startswith("video") else 1200)
    except asyncio.TimeoutError:
        raise ValueError("模型请求超时，请重试。")
    finally:
        meter.reset()
        proc.stdin.close()
        with contextlib.suppress(ProcessLookupError):
            proc.terminate() if os.name == "nt" else os.killpg(proc.pid, signal.SIGTERM)
        try:
            await asyncio.wait_for(proc.wait(), 3)
        except asyncio.TimeoutError:
            with contextlib.suppress(ProcessLookupError):
                proc.kill() if os.name == "nt" else os.killpg(proc.pid, signal.SIGKILL)
            await proc.wait()
