"""Exercise a real stdio connection, including schema refresh and legacy clients."""
import json
from pathlib import Path
import subprocess
import sys
import unittest

ADAPTER = Path(__file__).resolve().parents[1] / "Sources/OKut/Resources/okut_mcp.py"


def exchange(calls, *flags, version="2025-06-18"):
    requests = [{"id": 0, "method": "initialize", "params": {"protocolVersion": version}},
                {"method": "notifications/initialized"}]
    requests.extend({"id": i, "method": method, "params": params} for i, (method, params) in enumerate(calls, 1))
    raw = "\n".join(json.dumps({"jsonrpc": "2.0", **r}) for r in requests)
    output = subprocess.check_output([sys.executable, "-B", str(ADAPTER), *flags], input=raw, text=True)
    return [json.loads(line) for line in output.splitlines()]


def call(name, **arguments):
    return "tools/call", {"name": name, "arguments": arguments}


class DiscoveryTests(unittest.TestCase):
    def test_server_identity(self):
        self.assertEqual(exchange([])[0]["result"]["serverInfo"]["name"], "OKut")

    def test_opacity_is_discoverable_for_video_and_text(self):
        names = ["get_clip", "set_clip_properties", "set_keyframe", "set_keyframe_curve"]
        replies = exchange([call("search_tools", query="不透明度"),
                            call("load_tools", names=names + ["add_text", "add_video"]), ("tools/list", {})])
        self.assertTrue(set(names).issubset(replies[1]["result"]["structuredContent"]["names"]))
        fields = {t["name"]: t["inputSchema"]["properties"] for t in replies[-1]["result"]["tools"]}
        sections = fields["set_clip_properties"]["properties"]["properties"]
        for section in ("video", "text"):
            o = sections[section]["properties"]["opacity"]
            self.assertEqual((o["type"], o["minimum"], o["maximum"]), ("number", 0, 100))
        self.assertEqual(fields["add_text"]["style"], sections["text"])
        self.assertEqual(fields["add_video"]["properties"]["properties"]["video"], sections["video"])
        for name in ("set_keyframe", "set_keyframe_curve"):
            self.assertIn("opacity", fields[name]["property"]["enum"])

    def test_native_schema_loaded_once_and_connection_local(self):
        listing = ("tools/list", {})
        load = call("load_tools", names=["split_clip"])
        replies = exchange([listing, call("search_tools", query="切分"), load, listing, load])
        self.assertTrue(replies[0]["result"]["capabilities"]["tools"]["listChanged"])
        results = {r["id"]: r["result"] for r in replies if "id" in r}
        self.assertEqual({t["name"] for t in results[1]["tools"]},
                         {"get_project", "get_editing_guide", "search_tools", "load_tools"})
        guide = next(t for t in results[1]["tools"] if t["name"] == "get_editing_guide")
        self.assertIn("procedural-sfx", guide["inputSchema"]["properties"]["skill"]["enum"])
        self.assertEqual(results[2]["structuredContent"]["names"][0], "split_clip")
        self.assertEqual(len([r for r in replies if r.get("method") == "notifications/tools/list_changed"]), 1)
        legacy = exchange([listing], "--all-tools")[-1]["result"]["tools"]
        canonical = next(t for t in legacy if t["name"] == "split_clip")
        self.assertIn(canonical, results[4]["tools"])
        fresh = exchange([call("split_clip"), call("load_tools", names=["undo", "bogus"]), listing])
        self.assertIn("error", fresh[1])
        self.assertTrue(fresh[2]["result"]["isError"])
        self.assertEqual(results[1]["tools"], fresh[3]["result"]["tools"])

    def test_compact_index_in_older_protocol(self):
        reply = exchange([call("search_tools")], version="2024-11-05")[-1]["result"]
        names = json.loads(reply["content"][0]["text"])["names"]
        self.assertIn("batch_edit", names)
        self.assertNotIn("structuredContent", reply)


if __name__ == "__main__":
    unittest.main()
