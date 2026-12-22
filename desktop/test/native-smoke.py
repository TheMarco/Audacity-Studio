"""Exercise the packaged editor over stdio, never the user's existing session."""
import json
import queue
import subprocess
import sys
import threading

with subprocess.Popen([sys.argv[1], "--mcp"], stdin=subprocess.PIPE,
                      stdout=subprocess.PIPE, text=True, encoding="utf8") as child:
    replies = queue.Queue()
    def receive():
        for line in child.stdout:
            replies.put(line)
        replies.put(None)

    threading.Thread(target=receive, daemon=True).start()
    request_id = 0

    def request(method, params=None, notification=False):
        global request_id
        request_id += 1
        message = dict(jsonrpc="2.0", method=method, params=params or {})
        if not notification:
            message["id"] = request_id
        print(json.dumps(message), file=child.stdin, flush=True)
        if notification:
            return
        line = replies.get(timeout=45)
        assert line, "Studio exited before responding"
        reply = json.loads(line)
        assert reply.get("id") == request_id and "result" in reply, reply
        assert not reply["result"].get("isError"), reply
        return reply["result"]

    def call(name, **kwargs):
        return request("tools/call", dict(name=name, arguments=kwargs))["structuredContent"]

    try:
        init = request("initialize", dict(protocolVersion="2025-06-18",
            capabilities={}, clientInfo=dict(name="Studio smoke test", version="1")))
        assert "tools" in init["capabilities"]
        request("notifications/initialized", notification=True)
        tools = {t["name"] for t in request("tools/list")["tools"]}
        assert {"studio_mix","studio_split","studio_trim","studio_redo"}.issubset(tools)
        if "--engine" in sys.argv:
            assert {"studio_loudness","studio_spectral","studio_process"}.issubset(tools)
        assert call("studio_state")["tracks"] == []
        demo = call("studio_demo")
        assert len(demo["tracks"]) == 4
        solo = call("studio_mix", track=3, solo=True, gain=-2)
        assert solo["tracks"][2]["solo"] and solo["tracks"][2]["gain"] == -2
        cut = call("studio_split", track=1, clip=1, seconds=2.375)
        assert cut["tracks"][0]["clips"][1]["at"] == 2.375
        assert call("studio_undo")["tracks"] == solo["tracks"]
        assert call("studio_undo")["tracks"] == demo["tracks"]
        copy = call("studio_duplicate", track=1, clip=1, seconds=17)
        assert len(copy["tracks"][0]["clips"]) == 2
        assert call("studio_trim", track=1, clip=2, left=1)["tracks"][0]["clips"][1]["at"] == 18
        call("studio_undo")
        call("studio_undo")
        if "--engine" in sys.argv:
            before = call("studio_loudness", track=1, clip=1)
            assert before["hasSignal"]
            call("studio_process", track=1, clip=1, id="builtin:Amplify", params={"Ratio":0.5})
            after = call("studio_loudness", track=1, clip=1)
            assert 5.9 < before["samplePeakMaxDbfs"] - after["samplePeakMaxDbfs"] < 6.1, (before, after)
            call("studio_undo")
            result = call("studio_spectral", track=1, clip=1, start=0.2, end=1, low=300, high=600)
            assert result["seconds"] == demo["seconds"]
            call("studio_undo")
            print("Audacity native processing passed: loudness, -6 dB, spectral repair and undo")
        print("Native MCP smoke passed: demo, state, mix, split, duplicate, trim and undo")
    finally:
        child.terminate()
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            child.kill()
