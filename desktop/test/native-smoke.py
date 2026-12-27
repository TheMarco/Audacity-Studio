"""Exercise the packaged editor over stdio, never the user's existing session."""
import json
import os
import signal
import queue
import subprocess
import sys
import time
import threading

# Some Linux bundles use an outer launcher that inherits the editor's pipes.
# Isolate this test session so its child processes cannot outlive the smoke test.
isolated = sys.platform.startswith("linux")
with subprocess.Popen([sys.argv[1], "--mcp"], stdin=subprocess.PIPE,
                      stdout=subprocess.PIPE, text=True, encoding="utf8",
                      start_new_session=isolated) as child:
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
        try:
            line = replies.get(timeout=90 if method == "initialize" else 45)
        except queue.Empty as error:
            scope = (params or {}).get("name", method)
            raise AssertionError(f"Timed out waiting for {scope} from Studio") from error
        assert line, "Studio exited before responding"
        reply = json.loads(line)
        assert reply.get("id") == request_id and "result" in reply, reply
        assert not reply["result"].get("isError"), reply
        return reply["result"]

    def call(tool, **kwargs):
        return request("tools/call", dict(name=tool, arguments=kwargs))["structuredContent"]

    try:
        init = request("initialize", dict(protocolVersion="2025-06-18",
            capabilities={}, clientInfo=dict(name="Studio smoke test", version="1")))
        assert "tools" in init["capabilities"]
        print("Editor connected over stdio", flush=True)
        request("notifications/initialized", notification=True)
        tools = {t["name"] for t in request("tools/list")["tools"]}
        assert {"studio_mix","studio_split","studio_trim","studio_redo"}.issubset(tools)
        if "--engine" in sys.argv:
            assert {"studio_loudness","studio_spectral","studio_process"}.issubset(tools)
        assert call("studio_state")["tracks"] == []
        demo = call("studio_demo")
        assert len(demo["tracks"]) == 4
        assert demo["recordingState"] == "idle" and not demo["recording"]
        renamed = call("studio_rename", track=1, name="Voice • 東京")
        assert renamed["tracks"][0]["name"] == "Voice • 東京"
        assert call("studio_undo")["tracks"] == demo["tracks"]
        assert "studio_mix_peak" in tools
        mix = call("studio_mix_peak", rate=44100)
        assert 0 < mix["samplePeak"] < 5 and mix["frames"] == 44100 * 16, mix
        assert mix["bytes"] == mix["frames"] * 8 + 44
        print("Disk-backed demo and native 44.1 kHz render passed", flush=True)
        if "--native-audio" in sys.argv:
            playing = call("studio_transport", action="play")
            assert playing["audio"] == "native", playing
            time.sleep(1.5)
            progress = call("studio_state")
            assert progress["position"] > 0, progress
            assert call("studio_transport", action="stop")["audio"] == "idle"
            print("Native playback through the packaged editor passed", flush=True)
        grid = call("studio_grid", bpm=107.5, beats=6, unit=8, division="1/8")
        assert grid["grid"]["bpm"] == 107.5
        assert call("studio_undo")["grid"] == demo["grid"]
        rack = call("studio_rack", action="add", type="gain", db=-3)
        assert rack["masterRack"][0]["db"] == -3
        assert call("studio_undo")["masterRack"] == []
        split = call("studio_split_all", seconds=1.5)
        assert all(len(t["clips"]) == 2 for t in split["tracks"])
        slipped = call("studio_slip", track=1, clip=2, seconds=1)
        assert slipped["tracks"][0]["clips"][1]["sourceOffset"] == 1
        call("studio_undo")
        call("studio_move", track=1, clip=2, seconds=1.25)
        fade = call("studio_crossfade", track=1, clip=2)
        assert len(fade["tracks"][0]["clips"][1]["gainEnvelope"]) >= 32
        call("studio_undo")
        call("studio_undo")
        assert call("studio_undo")["tracks"] == demo["tracks"]
        solo = call("studio_mix", track=3, solo=True, gain=-2)
        assert solo["tracks"][2]["solo"] and solo["tracks"][2]["gain"] == -2
        cut = call("studio_split", track=1, clip=1, seconds=2.375)
        assert cut["tracks"][0]["clips"][1]["at"] == 2.375
        assert call("studio_undo")["tracks"] == solo["tracks"]
        assert call("studio_undo")["tracks"] == demo["tracks"]
        markers = call("studio_marker", title="Verse", start=.25, end=1.75)["markers"]
        assert markers == [dict(title="Verse", t0=.25, t1=1.75)]
        assert call("studio_undo")["markers"] == []
        fades = call("studio_fades", track=1, clip=1, fadeIn=1, fadeOut=.5)
        assert fades["tracks"][0]["clips"][0]["gainEnvelope"][0] == [0, 0]
        assert call("studio_undo")["tracks"] == demo["tracks"]
        envelope = call("studio_gain_point", track=1, clip=1, seconds=.25, level=.375)
        assert envelope["tracks"][0]["clips"][0]["gainEnvelope"][1][1] == .375
        assert call("studio_undo")["tracks"] == demo["tracks"]
        copy = call("studio_duplicate", track=1, clip=1, seconds=17)
        assert len(copy["tracks"][0]["clips"]) == 2
        assert call("studio_delete", track=1, clip=2)["tracks"] == demo["tracks"]
        assert call("studio_undo")["tracks"] == copy["tracks"]
        assert call("studio_trim", track=1, clip=2, left=1)["tracks"][0]["clips"][1]["at"] == 18
        call("studio_undo")
        call("studio_undo")
        if "--engine" in sys.argv:
            print("Timeline checks passed, testing packaged audio worker", flush=True)
            stretched = call("studio_stretch", track=1, clip=1, seconds=12.8)
            assert stretched["tracks"][0]["clips"][0]["length"] == 12.8
            assert call("studio_undo")["tracks"] == demo["tracks"]
            before = call("studio_loudness", track=1, clip=1)
            assert before["hasSignal"]
            call("studio_duplicate", track=1, clip=1, seconds=17)
            call("studio_process", track=1, clip=2, id="builtin:Amplify", params={"Ratio":0.5})
            for number, attenuation in [(1, 0), (2, 6.02)]:
                peak = call("studio_loudness", track=1, clip=number)["samplePeakMaxDbfs"]
                assert abs(before["samplePeakMaxDbfs"] - peak - attenuation) < .01
            assert call("studio_undo")["tracks"] == copy["tracks"]
            restored = call("studio_loudness", track=1, clip=2)
            assert abs(restored["samplePeakMaxDbfs"] - before["samplePeakMaxDbfs"]) < .001
            assert call("studio_undo")["tracks"] == demo["tracks"]
            fx = call("studio_source_fx", track=1, action="add", id="builtin:Amplify", params={"Ratio":0.5})
            assert fx["tracks"][0]["sourceFX"]["slots"][0]["params"]["Ratio"] == .5
            wet = call("studio_loudness", track=1, clip=1)
            assert 5.9 < before["samplePeakMaxDbfs"] - wet["samplePeakMaxDbfs"] < 6.1
            call("studio_source_fx", track=1, action="bypass")
            dry = call("studio_loudness", track=1, clip=1)
            assert abs(dry["samplePeakMaxDbfs"] - before["samplePeakMaxDbfs"]) < .001
            assert call("studio_source_fx", track=1, action="restore")["tracks"] == demo["tracks"]
            print("Reversible source chain, bypass and restore passed", flush=True)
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
        if isolated:
            try:
                os.killpg(child.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        else:
            child.terminate()
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            child.kill()
        if isolated:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
