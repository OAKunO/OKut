"""Live, transient estimates from actual model traffic. Official usage is accounted separately."""
import json
import time


class LiveUsage:
    def __init__(self, notify):
        self.notify = notify
        self.size = 0
        self.last = 0.0
        self.sent = 0

    def text(self, fragment):
        if not self.notify or not isinstance(fragment, str) or not fragment:
            return
        self.size += len(fragment.encode("utf-8"))
        estimate = (self.size + 3) // 4
        now = time.monotonic()
        if estimate != self.sent and (not self.sent or now - self.last >= 0.08):
            self.notify({"type": "usage.estimate", "tokens": estimate})
            self.last, self.sent = now, estimate

    def reset(self):
        if self.sent:
            self.notify({"type": "usage.estimate", "tokens": 0})
        self.size = self.sent = 0


async def read_response(stdout, meter):
    """Read Responses SSE as it arrives; custom providers can also return ordinary JSON."""
    payload, ordinary, output = [], [], []
    response, status, received = None, "", 0

    def dispatch():
        nonlocal response
        if not payload:
            return
        text = "\n".join(payload)
        payload.clear()
        if text == "[DONE]":
            return
        event = json.loads(text)
        kind = event.get("type")
        if kind in ("response.output_text.delta", "response.reasoning_text.delta",
                    "response.reasoning_summary_text.delta", "response.function_call_arguments.delta",
                    "response.reasoning.delta", "response.refusal.delta"):
            delta = event.get("delta")
            meter.text(delta)
            if kind == "response.output_text.delta" and isinstance(delta, str):
                output.append(delta)
        elif kind in ("response.completed", "response.failed", "response.incomplete"):
            response = event.get("response") or {}
        elif kind == "error":
            response = {"status": "failed"}

    async for chunk in stdout:
        received += len(chunk)
        if received > 16_000_000:
            raise ValueError("云端回复过大。")
        line = chunk.decode("utf-8").rstrip("\r\n")
        if line.startswith("OKUT-HTTP:"):
            status = line[10:]
        elif line.startswith("data:"):
            payload.append(line[5:].lstrip(" "))
        elif not line:
            dispatch()
        elif not line.startswith((":", "event:", "id:", "retry:")):
            ordinary.append(line)
    dispatch()
    if ordinary and (status.startswith("2") or status in ("400", "422")):
        try:
            response = json.loads("\n".join(ordinary))
        except ValueError:
            if status.startswith("2"):
                raise ValueError("模型服务没有返回有效的 JSON 或事件流。") from None
    return status, response, "".join(output)
