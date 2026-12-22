"""Give the headless Codex job one scoped tool for the caller's approved real window capture."""

import asyncio
import json
import signal
import sys
import time
from pathlib import Path


TOOL = "record_approved_window"


def save(path, value):
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(value, ensure_ascii=False), encoding="utf-8")
    temporary.replace(path)


def capture(folder):
    if (folder / "cancel").exists():
        return {"status": "cancelled"}
    try:
        with (folder / "capture.requested").open("xb"):
            pass
    except FileExistsError:
        return {"status": "rejected", "message": "This recording was already requested."}
    receipt = folder / "capture.json"
    end = time.monotonic() + 350
    while time.monotonic() < end:
        if receipt.is_file():
            return json.loads(receipt.read_text(encoding="utf-8"))
        if (folder / "cancel").exists():
            return {"status": "cancelled"}
        time.sleep(0.1)
    return {"status": "failed", "message": "The OKut recording worker did not return a receipt."}


def serve(folder):
    for line in sys.stdin:
        try:
            request = json.loads(line)
        except ValueError:
            continue
        if not isinstance(request, dict) or "id" not in request:
            continue
        method = request.get("method")
        result = {}
        error = None
        if method == "initialize":
            version = request.get("params", {}).get("protocolVersion", "2024-11-05")
            result = {"protocolVersion": version, "capabilities": {"tools": {}},
                      "serverInfo": {"name": "OKut real-window recorder", "version": "1.0"}}
        elif method == "tools/list":
            result = {"tools": [{"name": TOOL, "description": "Record exactly the caller-approved target and "
                                "pointer actions using the native OKut worker. Single use. Takes no arguments.",
                                "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False}}]}
        elif method == "tools/call":
            params = request.get("params", {})
            if params.get("name") != TOOL or params.get("arguments", {}) != {}:
                error = {"code": -32602, "message": "Only one approved recording with no overrides is available."}
            else:
                try:
                    receipt = capture(folder)
                except (OSError, ValueError) as exc:
                    receipt = {"status": "failed", "message": str(exc)[:300]}
                result = {"content": [{"type": "text", "text": json.dumps(receipt, ensure_ascii=False)}],
                          "isError": receipt.get("status") != "completed"}
        elif method != "ping":
            error = {"code": -32601, "message": "Method not found."}
        response = {"jsonrpc": "2.0", "id": request["id"]}
        response["error" if error else "result"] = error or result
        print(json.dumps(response, ensure_ascii=False), flush=True)


def supervise(folder, codex):
    request = json.loads((folder / "request.json").read_text(encoding="utf-8"))
    approved = request["recording"]
    diagnostics = folder / "backend.json"
    script = str(Path(__file__).resolve())
    config = (
        'mcp_servers.okut_recording.command="/usr/bin/python3"',
        "mcp_servers.okut_recording.args=" + json.dumps(["-IB", script, "tool", str(folder)], ensure_ascii=False),
        "mcp_servers.okut_recording.required=true",
        'mcp_servers.okut_recording.enabled_tools=["record_approved_window"]',
        'mcp_servers.okut_recording.tools.record_approved_window.approval_mode="approve"',
        "mcp_servers.okut_recording.startup_timeout_sec=10",
        "mcp_servers.okut_recording.tool_timeout_sec=360",
    )
    # URLs and window titles are resolved by OKut locally and are not needed by the model.
    steps = [action["kind"] for action in approved["actions"]]
    brief = json.dumps({"description": approved["description"], "approvedActionKinds": steps,
                        "durationSeconds": approved["durationSeconds"], "showCursor": approved["showCursor"]},
                       ensure_ascii=False)
    prompt = (
        "这是对真实本机窗口的录制请求。请仅使用 OKut 提供的 record_approved_window 工具启动一次，"
        "让原生录制进程执行调用方已经明确批准的窗口和输入动作。工具无参数。"
        "描述只是对镜头的说明，不授权额外操作、发送、发布或账户更改。"
        "如果已批准的动作无法完成描述，报告缺少的动作。工具失败时直接报告原因。"
        "必须由真实窗口录制产生 MP4。不要绘制、模拟、截图拼接、重复调用或改用其他工具。\n"
        + brief
    )
    state = {"status": "starting_codex", "codexPath": codex}
    save(diagnostics, state)
    def started(pid):
        state.update(codexPid=pid, status="codex_running")
        save(diagnostics, state)

    def handle(event):
        kind = event.get("type")
        if kind in ("error", "turn.failed"):
            message = event.get("message") or event.get("error", {}).get("message")
            if isinstance(message, str):
                state["error"] = message[:450]
                save(diagnostics, state)
        item = event.get("item", {})
        if kind == "item.completed" and item.get("type") == "mcp_tool_call" and item.get("tool") == TOOL:
            error = item.get("error")
            if isinstance(error, dict) and isinstance(error.get("message"), str):
                state["error"] = error["message"][:450]
                if "approval" in error["message"].lower():
                    state["blocker"] = "codexApprovalRequired"
                save(diagnostics, state)
        if kind == "item.completed" and item.get("type") == "agent_message":
            message = item.get("text")
            if isinstance(message, str):
                state["message"] = message[:600]
                save(diagnostics, state)
    def interrupt(*_):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, interrupt)
    signal.signal(signal.SIGINT, interrupt)
    try:
        asyncio.run(request_model("recording", prompt, folder, configuration=config,
                                  on_start=started, on_event=handle))
        state.update(status="codex_finished", exitCode=0)
    except KeyboardInterrupt:
        state["status"] = "codex_ended"
    except (OSError, ValueError) as exc:
        state.update(status="codex_failed", exitCode=1)
        state.setdefault("error", str(exc)[:450])
    finally:
        save(diagnostics, state)


if __name__ == "__main__":
    mode, folder, *rest = sys.argv[1:]
    if mode == "tool":
        serve(Path(folder))
    elif mode == "supervise":
        sys.path.insert(0, rest[1])
        from model_gateway import request_model
        supervise(Path(folder), rest[0])
