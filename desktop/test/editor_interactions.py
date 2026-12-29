"""Optional desktop UI checks using real Chromium pointer and focus events."""
import base64
import functools
import io
import json
import os
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import struct
import sys
import threading
import wave

from playwright.sync_api import sync_playwright


class Assets(SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


def fixture():
    data = io.BytesIO()
    with wave.open(data, "wb") as audio:
        audio.setparams((1, 2, 48000, 0, "NONE", ""))
        audio.writeframes(struct.pack("<h", 6400) + bytes(2 * 47999))
    return data.getvalue()


def load(page, *names):
    data = fixture()
    page.set_input_files("#files", [
        {"name": name + ".wav", "mimeType": "audio/wav", "buffer": data}
        for name in names
    ])
    page.wait_for_function("n => document.querySelectorAll('#rows .row').length === n", arg=len(names))
    if page.locator("#deck").is_hidden():
        page.click("#mixer")


def save(page):
    return saved_audio(page)[0]


def saved_audio(page):
    with page.expect_download() as result:
        page.click("#save")
    data = result.value.path().read_bytes()
    assert data[:4] == b"ASDP"
    length = struct.unpack_from("<I", data, 4)[0]
    return json.loads(data[8:8+length]), data, 8 + ((length + 3) // 4) * 4


def reopen(page, data):
    page.reload()
    page.wait_for_function("!!document.querySelector('#files').onchange")
    page.set_input_files("#files", {"name": "Session.asdp", "mimeType": "application/octet-stream",
                                    "buffer": data})
    page.wait_for_selector(".clip.selected")


def swipe(page, target, start, end):
    box = target.bounding_box()
    y = box["y"] + min(box["height"] / 2, 48)
    page.mouse.move(box["x"] + start * box["width"], y)
    page.mouse.down()
    page.mouse.move(box["x"] + end * box["width"], y, steps=8)
    page.mouse.up()


def mock_device(page, mode):
    # Replace only the audio interface. The real transport, stream decoding,
    # timeline, project writer and browser downloads are exercised below.
    page.evaluate("""mode => {
        const multi = mode === 'multi';
        window.released = 0;
        const levels = multi ? [.375, .125, .5, .25] : mode === 'count' ? [] : [.375];
        window.__TAURI__ = {core:{invoke:async (cmd, args) => {
            if (cmd === 'audio_devices')
                return {input:'Interface',inputs:[{name:'Interface',channels:{48000:4}}]};
            if (cmd === 'audio_start') { window.captured = args.plan.options; return [48000, 48000]; }
            if (cmd === 'audio_status') {
                const out = new Float32Array(2052+levels.length);
                out[2] = .5;
                out.set(levels, 2052);
                const header = new DataView(out.buffer);
                header.setBigUint64(0, BigInt(captured.captureLimit || (multi ? 12000 : 48001)), true);
                if (mode === 'punch') header.setUint32(12,4,true);
                return out.buffer;
            }
            if (cmd === 'audio_stop') {
                if (mode === 'count') return null;
                return {frames:multi ? 48000 : captured.captureLimit, delay:multi ? 137 : 0,
                        channels:levels.length,flags:multi ? 3 : 0};
            }
            if (cmd === 'audio_take_read') {
                const pcm = new Float32Array(args.frames*levels.length);
                const length = (captured.captureLimit-9600)/3;
                for (let i=0; i<args.frames; ++i) {
                    if (multi) pcm.set(levels,4*i);
                    else {
                        const pass = Math.floor((args.start+i-4800)/length);
                        if (pass>=0 && pass<3) pcm[i]=(pass+1)/8;
                    }
                }
                return pcm.buffer;
            }
            if (cmd === 'audio_take_release') { ++window.released; return; }
            if (cmd === 'audio_release' || cmd === 'audio_source') return;
            throw Error('Unexpected audio request '+cmd);
        }}};
    }""", mode)


def multichannel_take(page):
    mock_device(page, "multi")
    page.click("#record-setup")
    page.click("#patch-four")
    inputs = page.locator('#patch-list select[aria-label="Input channel"]')
    inputs.nth(0).select_option("2")
    assert page.is_disabled("#patch-apply")
    for i, channel in enumerate([0, 3, 1], start=1):
        inputs.nth(i).select_option(str(channel))
    page.click("#patch-apply")
    page.click("#rec")
    page.wait_for_function("document.querySelector('#input-meters meter')?.value > 0")
    assert page.evaluate("captured.captureSources") == [2, 0, 3, 1]
    levels = page.locator("#input-meters meter").evaluate_all("ms => ms.map(m=>m.value)")
    assert levels == [.375, .125, .5, .25]
    page.click("#stop")
    page.wait_for_function("window.released === 1")
    assert "disk" in page.inner_text("#message")
    page.evaluate("delete window.__TAURI__")
    doc, data, offset = saved_audio(page)
    assert [t["name"] for t in doc["tracks"]] == ["Input 3", "Input 1", "Input 4", "Input 2"]
    for i, t in enumerate(doc["tracks"]):
        c = t["clips"][0]
        assert c["at"] == 137 and c["frames"] == 48000 and t["count"] == 1
        for frame in (0, 127, 47999):
            assert struct.unpack_from("<f", data, offset+4*(i*48000+frame))[0] == levels[i]
    page.click("#undo")
    assert page.locator("#rows .row").count() == 0
    page.click("#redo")
    assert page.locator("#rows .row").count() == 4


def punch_and_comp(page):
    load(page, "Voice")
    page.click("#wave")
    swipe(page, page.locator(".clip.selected"), .3, .7)
    mock_device(page, "punch")
    page.click("#edit-menu summary")
    page.click("#punch-record")
    page.fill("#punch-passes", "3")
    page.fill("#punch-lead", "0.1")
    page.fill("#punch-tail", "0.1")
    page.click("#punch-start")
    page.wait_for_selector("#takes-dialog[open]")
    assert page.evaluate("window.released") == 1
    assert page.locator(".take-lane").count() == 4
    timing = page.evaluate("captured.punch")
    assert timing["passes"] == 3
    page.evaluate("delete window.__TAURI__")
    page.locator(".take-lane button").nth(1).click()
    swipe(page, page.locator(".take-lane canvas").nth(3), .5, 1.01)
    page.click("#takes-precise")
    page.fill("#takes-from", "120")
    page.fill("#takes-until", "120")
    assert page.is_disabled("#takes-use")
    page.fill("#takes-until", "480")
    page.select_option("#takes-source", "2")
    page.click("#takes-use")
    assert "Frames 120 to 480" in page.locator(".take-lane canvas").nth(2).get_attribute("aria-label")
    page.click("#takes-back")
    page.click("#takes-preview")
    page.wait_for_function("document.querySelector('#takes-preview').textContent === 'Stop'")
    page.wait_for_function("document.querySelector('#takes-preview').textContent === 'Preview joins'")
    page.click("#takes-apply")
    doc, data, offset = saved_audio(page)
    assert len(doc["tracks"]) == 1
    f = doc["tracks"][0]["clips"][0]["takes"][0]
    assert [row[1] for row in f["cuts"]] == [1, 3]
    assert timing["from"] == f["offset"] and timing["frames"] == f["frames"]
    for frame, value in ((-1, 0), (512, .125), (f["frames"]-512, .375), (f["frames"], 0)):
        assert struct.unpack_from("<f", data, offset+4*(f["offset"]+frame))[0] == value
    page.click("#edit-menu summary")
    page.click("#choose-takes")
    page.locator(".take-lane button").nth(2).click()
    page.click("#takes-apply")
    page.click("#undo")
    assert save(page) == doc
    reopen(page, data)
    page.click(".clip.selected", button="right")
    page.click('[data-action="choose-takes"]')
    page.select_option("#takes-copy", "1")
    page.locator("#rows .row").nth(1).wait_for()
    copy = save(page)["tracks"][1]
    assert copy["mute"] and copy["size"] == f["frames"]+4800

    # Work with an actual multichannel take archive through the editor commands.
    reopen(page, data)
    page.locator("#rows .clip b").first.dblclick()
    page.check("#clip-muted")
    page.click("#clip-apply")
    muted = save(page)
    page.keyboard.press("Control+d")
    duplicate, saved, _ = saved_audio(page)
    twin = duplicate["tracks"][1]["clips"][0]
    assert twin["muted"] and twin["takes"] == muted["tracks"][0]["clips"][0]["takes"]
    page.click("#undo")
    assert save(page) == muted
    page.click("#wave")
    page.keyboard.press("Control+c")
    page.keyboard.press("Control+a")
    page.keyboard.press("Control+v")
    assert page.inner_text("#message").startswith("Pasted clip into")
    replaced, replacement, _ = saved_audio(page)
    copied, = replaced["tracks"][0]["clips"]
    assert copied["muted"] and copied["takes"] == twin["takes"]
    assert copied["frames"] == muted["tracks"][0]["clips"][0]["frames"]
    page.click("#undo")
    assert save(page) == muted
    page.click("#multi")
    page.keyboard.press("Control+x")
    assert not save(page)["tracks"][0]["clips"]
    page.click("#edit-menu summary")
    page.click("#paste-new")
    pasted = save(page)["tracks"][0]["clips"][0]
    assert pasted["muted"] and pasted["takes"] == twin["takes"]
    reopen(page, replacement)
    assert save(page) == replaced
    reopen(page, saved)
    assert save(page)["tracks"][1]["clips"][0] == twin


def click_monitor(page):
    page.click("#metronome")
    page.select_option("#click-mode", "both")
    page.select_option("#click-bars", "1")
    assert "2.00" in page.text_content("#click-detail")
    page.fill("#click-bpm", "401")
    assert page.is_disabled("#click-apply")
    page.fill("#click-bpm", "120")
    page.click("#click-apply")
    page.reload()
    page.wait_for_function("document.querySelector('#metronome').getAttribute('aria-pressed') === 'true'")
    heard, printed = page.evaluate("""async () => {
        const {graph}=await import('/audio.js');
        const {clickPlan,clickSettings}=await import('/metronome.js');
        const {makeTrack}=await import('/session.js');
        const plan=clickPlan(clickSettings(),null,false);
        const out=[];
        for (const monitor of [{},false]) {
            const ctx=new OfflineAudioContext(2,48000,48000);
            const track=makeTrack('Silent',[new Float32Array(48000)]);
            const stream=graph(ctx,[track],0,monitor,false,46000,[],0,[],plan);
            const pcm=(await ctx.startRendering()).getChannelData(0);
            out.push([pcm[1016],pcm[25020],pcm.filter(x=>x!==0).length]);
            stream.stop();
        }
        return out;
    }""")
    assert heard[0] > .12 and .07 < heard[1] < .09
    assert printed == [0, 0, 0]
    mock_device(page, "count")
    page.click("#rec")
    page.wait_for_function("document.querySelector('#message').textContent.includes('1 s')")
    assert page.evaluate("captured.click.bars") == 1
    page.click("#stop")
    page.wait_for_function("document.querySelector('#message').textContent.includes('Count-in cancelled')")
    assert page.locator("#rows .row").count() == 0 and page.is_enabled("#rec")


def targeted_split(page):
    # Feed the editor through its normal MCP loop. Only the stdio bridge is stubbed.
    page.add_init_script("""{
        const win = {onCloseRequested() {}};
        window.__TAURI__ = {window:{getCurrentWindow:()=>win},core:{invoke: async (cmd,args)=>{
            if(cmd==='mcp_enabled')return true;
            if(cmd==='next_request')return new Promise(send=>window.request=send);
            if(cmd==='send_reply')window.reply(JSON.parse(args.line).result);
            return false;
        }}};
        window.call=(name,args={})=>new Promise(resolve=>{
            window.reply=resolve;
            window.request(JSON.stringify({jsonrpc:'2.0',id:1,method:'tools/call',
                params:{name,arguments:args}}));
        });
    }""")
    page.reload()
    page.wait_for_function("!!window.request")
    page.evaluate("""async () => {
        const {makeTrack,pack}=await import('/session.js');
        const tracks=['Lead','Backing','Room'].map(name=>makeTrack(name,[new Float32Array(48000),new Float32Array(48000)]));
        for(const t of tracks)t.clips[0].group=1;
        tracks[2].clips[0].locked=true;
        const items=new DataTransfer();
        items.items.add(new File([pack(tracks)],'Linked.asdp'));
        const input=document.querySelector('#files');
        input.files=items.files;
        input.dispatchEvent(new Event('change'));
    }""")
    page.locator("#rows .clip").nth(2).wait_for()
    before = page.evaluate("call('studio_state')")["structuredContent"]["tracks"]
    assert page.evaluate("call('studio_split',{track:3,clip:1,seconds:.5})")["isError"]
    cut = page.evaluate("call('studio_split',{track:2,clip:1,seconds:.5})")["structuredContent"]["tracks"]
    assert [len(t["clips"]) for t in cut] == [1, 2, 1]
    assert cut[1]["clips"][1]["at"] == .5
    assert page.evaluate("call('studio_undo')")["structuredContent"]["tracks"] == before

    # A channel choice belongs to the current track. An assistant edit can
    # change focus without the usual click on a mixer strip.
    page.click("#wave")
    channel = "#rows .featured [data-channel][aria-pressed=true]"
    page.click('#rows .featured [data-channel="1"]')
    assert page.inner_text(channel) == "Right"
    assert not page.evaluate("call('studio_mix',{track:1,gain:-2})").get("isError")
    assert page.inner_text(channel) == "Right"
    assert not page.evaluate("call('studio_mix',{track:2,gain:-2})").get("isError")
    assert page.inner_text(channel) == "Both"
    page.click('#rows .featured [data-channel="0"]')
    page.evaluate("call('studio_undo')")
    assert page.inner_text(channel) == "Both"


def split_cut_overlap(page):
    page.evaluate("""async () => {
        const {makeTrack,pack}=await import('/session.js');
        const t=makeTrack('Overlap',[new Float32Array(96000).fill(.2)]);
        t.clips=[{at:0,start:0,frames:48000,label:'First',muted:true},
                 {at:24000,start:48000,frames:48000,label:'Second',locked:true}];
        const items=new DataTransfer();
        items.items.add(new File([pack([t])],'Overlap.asdp'));
        const input=document.querySelector('#files');
        input.files=items.files;
        input.dispatchEvent(new Event('change'));
    }""")
    page.locator("#rows .clip").nth(1).wait_for()
    page.locator("#rows .clip").first.click(position={"x":25,"y":42})
    before = save(page)
    first, second = before["tracks"][0]["clips"]
    page.keyboard.press("Control+Alt+x")
    after, data, _ = saved_audio(page)
    assert after["tracks"][0]["clips"] == [second]
    page.click("#undo")
    assert save(page) == before
    page.click("#edit-menu summary")
    page.click("#paste-new")
    pasted = save(page)["tracks"][0]["clips"][0]
    assert pasted["muted"] and pasted["frames"] == first["frames"]
    reopen(page, data)
    assert save(page) == after


def paired_transitions(page):
    # An actual double click must hit the intended edge, including when the
    # middle clip has a transition at each end.
    page.evaluate("""async () => {
        const {makeTrack,pack}=await import('/session.js');
        const t=makeTrack('Three passes',[new Float32Array(48000).fill(.18)]);
        t.clips=[0,36000,72000].map(at=>({at,start:0,frames:48000}));
        t.clips[1].curve=[[0,.45],[.48,.7],[.63,.8],[1,.6]];
        const items=new DataTransfer();
        items.items.add(new File([pack([t])],'Passes.asdp'));
        const input=document.querySelector('#files');
        input.files=items.files;
        input.dispatchEvent(new Event('change'));
    }""")
    page.locator(".clip").nth(2).wait_for()

    def open_join(index):
        page.wait_for_function("!document.querySelector('main').inert")
        box = page.locator(".clip").nth(index).bounding_box()
        page.mouse.dblclick(box["x"]+.105*box["width"], box["y"]+42)
        page.wait_for_selector("#transition-dialog[open]")

    def change(ms, outgoing, incoming):
        page.fill("#transition-width", str(ms))
        page.uncheck("#transition-link")
        page.select_option("#transition-out", str(outgoing))
        page.select_option("#transition-in", str(incoming))
        page.click("#transition-apply")
        page.wait_for_function("!document.querySelector('main').inert")

    open_join(1)
    page.fill("#transition-width", "251")
    assert page.is_disabled("#transition-apply")
    change(200, 0, 2)
    open_join(2)
    change(75, 3, 0)
    doc, data, _ = saved_audio(page)
    reopen(page, data)
    open_join(1)
    assert page.input_value("#transition-width") == "200"
    assert page.input_value("#transition-in") == "2"
    change(250, 1, 1)
    open_join(2)
    assert page.input_value("#transition-width") == "75"
    assert page.input_value("#transition-out") == "3"
    page.click("#transition-dialog button[formnovalidate]")
    page.click("#undo")
    assert save(page)["tracks"] == doc["tracks"]
    page.click("#redo")
    open_join(1)
    change(200, 0, 2)
    open_join(2)
    change(75, 3, 0)
    assert save(page)["tracks"] == doc["tracks"]


def waveform_cue_edits(page):
    load(page, "Host")
    page.click("#marks")
    page.fill("#marker-title", "Breath")
    page.fill("#marker-start", "0.75")
    page.fill("#marker-end", "0.76")
    page.select_option("#cue-kind", "2")
    page.select_option("#cue-mode", "2")
    page.click("#marker-save")
    page.click("#wave")
    swipe(page, page.locator(".clip.selected"), .15, .30)
    page.keyboard.press("Control+x")
    cut, data, _ = saved_audio(page)
    samples = cut["tracks"][0]["clips"][0]["frames"]
    assert 40000 < samples < 42000
    cue = cut["markers"][0]
    assert round(cue["t0"]*48000) == cue["anchor"]["source"] == samples - 12000
    page.click("#undo")
    assert save(page)["markers"][0]["t0"] == .75
    page.click("#redo")
    page.keyboard.press("Control+v")
    restored = save(page)
    assert restored["markers"][0]["t0"] == .75
    assert restored["tracks"][0]["size"] == 48000
    reopen(page, data)
    assert save(page)["markers"] == cut["markers"]


def reusable_tracks(page):
    def command(selector):
        page.click("#edit-menu summary")
        page.click(selector)

    load(page, "Host", "Remote")
    page.locator(".clip").first.click()
    page.keyboard.press("Control+x")
    first = save(page)["tracks"]
    assert len(first) == 2 and first[0]["size"] == 0 and first[0]["clips"] == []
    command("#new-stereo")
    command("[data-edit=up]")
    lanes = save(page)["tracks"]
    assert lanes[1]["count"] == 2 and lanes[1]["size"] == 0
    command("#delete-track")
    page.click("#yes")
    assert len(save(page)["tracks"]) == 2
    page.click("#undo")
    assert save(page)["tracks"] == lanes
    page.locator(".lane").first.click(position={"x": 8, "y": 55})
    page.click("#home")
    page.keyboard.press("Control+v")
    restored, data, start = saved_audio(page)
    assert len(restored["tracks"]) == 3 and restored["tracks"][0]["size"] == 48000
    assert struct.unpack_from("<f", data, start)[0] == 6400/32768
    assert restored["tracks"][1]["size"] == 0
    page.click("#undo")
    assert save(page)["tracks"] == lanes
    page.click("#redo")
    reopen(page, data)
    assert save(page)["tracks"] == restored["tracks"]


def paste_clip_effects(page):
    # Use a real project with two clips and different clip effects.
    project = page.evaluate("""async () => {
        const {makeTrack, pack} = await import('./session.js');
        const {slot} = await import('./rack.js');
        const t = makeTrack('Voice', [new Float32Array(4800).fill(.3)]);
        t.clips = [{at:0, start:0, frames:2400, rack:[{...slot('gain'), db:-12}]},
                   {at:2400, start:2400, frames:2400, rack:[slot('highpass')]}];
        return [...new Uint8Array(pack([t]))];
    }""")
    reopen(page, bytes(project))
    page.click("#wave")
    clips = page.locator("#rows .clip")
    swipe(page, clips.first, .2, .6)
    page.keyboard.press("Control+c")
    swipe(page, clips.nth(1), .3, .7)
    page.keyboard.press("Control+v")
    header, saved, _ = saved_audio(page)
    result = sorted(header["tracks"][0]["clips"], key=lambda c: c["at"])
    assert [c["rack"][0]["type"] for c in result] == ["gain", "highpass", "gain", "highpass"]
    assert result[2]["rack"][0]["db"] == -12
    page.click("#undo")
    assert len(save(page)["tracks"][0]["clips"]) == 2
    reopen(page, saved)
    assert save(page)["tracks"] == header["tracks"]


def paste_passage(page):
    data = io.BytesIO()
    with wave.open(data, "wb") as audio:
        audio.setparams((1, 2, 48000, 0, "NONE", ""))
        audio.writeframes(struct.pack("<h", 8192) * 48000)
    page.set_input_files("#files", {"name":"Voice.wav","mimeType":"audio/wav","buffer":data.getvalue()})
    page.wait_for_selector(".clip.selected")
    page.click("#wave")
    swipe(page, page.locator(".clip.selected"), .1, .5)
    page.keyboard.press("Control+c")
    box = page.locator(".clip.selected").bounding_box()
    page.mouse.click(box["x"] + box["width"] * .5, box["y"] + 48)
    page.click("#split")
    before = save(page)
    first, second = before["tracks"][0]["clips"]
    for mode in ["paste", "insert", "mix", "overwrite"]:
        swipe(page, page.locator("#rows .clip").first, .8, .9)
        if mode == "paste":
            page.keyboard.press("Control+v")
        else:
            page.click("#edit-menu summary")
            page.click("#paste-special")
            page.select_option("#paste-mode", mode)
            page.fill("#paste-source", "-6")
            page.click("#paste-apply")
        header, saved, offset = saved_audio(page)
        left, right = header["tracks"][0]["clips"]
        assert right["at"] == left["at"] + left["frames"]
        assert right["frames"] == second["frames"]
        if mode in ("paste", "insert"):
            expected = .35 if mode == "paste" else .4
            assert abs(right["at"] - second["at"] - expected*48000) < 175
        else:
            assert right["at"] == second["at"]
            def sample(clip, i):
                return struct.unpack_from("<f", saved, offset + (clip["start"]+i)*4)[0]
            want = .25 * 10**(-6/20) + (.25 if mode == "mix" else 0)
            assert abs(sample(left, left["frames"]-1) - want) < .00001
            assert abs(sample(right, 0) - want) < .00001
            assert sample(right, right["frames"]-1) == .25
        page.click("#undo")
        assert save(page) == before
    reopen(page, saved)
    assert save(page)["tracks"] == header["tracks"]


def document_tabs(page):
    # Observe only the two live looping sources. The offline renders and
    # comparison use real Web Audio and the version survives a page reload.
    page.set_input_files("#tab-files", [
        {"name":name+".wav", "mimeType":"audio/wav", "buffer":fixture()}
        for name in ("Source", "Destination")
    ])
    tabs = page.locator(".doc-tab")
    page.wait_for_function("document.querySelectorAll('.doc-tab').length === 2")
    tabs.first.click()
    swipe(page, page.locator(".clip.selected"), .3, .7)
    page.keyboard.press("Control+c")
    first = page.inner_text("#selection")
    tabs.last.click()
    swipe(page, page.locator(".clip.selected"), .1, .16)
    page.keyboard.press("Control+v")
    assert save(page)["tracks"][0]["size"] > 48000
    page.click("#undo")
    assert save(page)["tracks"][0]["size"] == 48000
    swipe(page, page.locator(".clip.selected"), .2, .45)
    page.click("#plus")
    zoom = page.input_value("#zoom")
    second = page.inner_text("#selection")
    tabs.first.click()
    assert page.inner_text("#selection") == first
    page.click("#close-tab")
    page.click("#yes")
    page.wait_for_selector("#close-tab", state="hidden")
    assert page.input_value("#zoom") == zoom
    assert page.inner_text("#selection") == second
    page.click("#redo")
    assert save(page)["tracks"][0]["size"] > 48000
    page.click("#edit-menu summary")
    page.click("#paste-new")
    cut = save(page)
    assert abs(cut["tracks"][0]["size"] - 19200) < 100

    def library():
        page.click("#media-menu summary")
        page.click("#documents")
        page.click("#versions")

    library()
    page.fill("#library-name","Natural")
    page.click("#library-save")
    page.wait_for_selector("#library-items strong")
    page.click("#library [value=cancel]")
    _, document, _ = saved_audio(page)
    reopen(page,document)
    page.click("#wave")
    swipe(page, page.locator(".clip.selected"), .2, .7)
    page.evaluate("""() => {
      window.auditions = [];
      const start=AudioBufferSourceNode.prototype.start;
      AudioBufferSourceNode.prototype.start=function(...args){
        if(this.loop && this.context instanceof AudioContext)
          window.auditions.push({size:this.buffer.length,when:args[0]});
        return start.apply(this,args)
      };
    }""")
    library()
    page.locator("#library-items button",has_text="Compare").click()
    page.wait_for_selector("#compare-a")
    loops = page.evaluate("window.auditions")
    assert len(loops)==2 and loops[0]==loops[1] and abs(loops[0]["size"]-9600)<110, loops
    page.click("#compare-b")
    page.click("#compare-a")
    page.fill("#library-query","Missing")
    assert page.is_hidden("#compare-stop")
    page.fill("#library-query","Natural")
    page.locator("#library-items button",has_text="Open copy").click()
    page.wait_for_function("document.querySelectorAll('.doc-tab').length === 2")
    assert save(page)["tracks"] == cut["tracks"]


def speech_edits(page):
    # A reply quieter than the host must still block the proposed cut.
    def voice(name, spans):
        data = io.BytesIO()
        pcm = bytearray(48000*2*5)
        for start, stop, level in spans:
            pcm[2*start:2*stop] = struct.pack("<h", level) * (stop-start)
        with wave.open(data, "wb") as audio:
            audio.setparams((1, 2, 48000, 0, "NONE", ""))
            audio.writeframes(pcm)
        return {"name":name+".wav", "mimeType":"audio/wav", "buffer":data.getvalue()}

    page.set_input_files("#files", [voice("Host", [(0,48000,10000),(192000,240000,10000)]),
                                    voice("Guest", [(120000,124800,300)])])
    page.wait_for_selector("#rows .clip")
    original = save(page)

    def open_review():
        page.click("#edit-menu summary")
        page.click("#speech-edit")
        page.wait_for_selector("#speech-mode")

    open_review()
    assert page.locator('#speech-tracks [aria-label^="Listen"]:checked').count() == 2
    page.click("#speech-scan")
    rows = page.locator("#speech-rows input")
    rows.first.wait_for()
    assert rows.count() == 2
    rows.last.check()
    page.click("#speech-apply")
    edited = save(page)
    for track in edited["tracks"]:
        assert len(track["clips"]) == 2
        assert track["clips"][0]["frames"] >= 124800
    page.click("#undo")
    assert save(page) == original

    open_review()
    page.select_option("#speech-mode", "text")
    words = [{"speaker":"Host", "word":"take", "start":.1, "end":.3},
             {"speaker":"Host", "word":"two", "start":.3, "end":.6},
             {"speaker":"Guest", "word":"take", "start":1.0, "end":1.25},
             {"speaker":"Guest", "word":"two", "start":1.25, "end":1.5},
             {"speaker":"Host", "word":"finished", "start":3, "end":3.5}]
    page.set_input_files("#speech-file", {"name":"Dialog.json", "mimeType":"application/json",
                                           "buffer":json.dumps({"words":words}).encode()})
    page.wait_for_function("document.querySelector('#speech-notice').textContent.includes('Imported')")
    page.fill("#speech-query", "TAKE two")
    assert rows.count() == 2
    rows.last.check()
    page.fill("#speech-query", "finished")
    rows.first.check()
    page.click("#speech-checks")
    assert rows.count() == 2
    assert "Guest" in page.inner_text("#speech-rows")
    assert page.locator("#speech-rows :checked").count() == 2
    rows.last.click()
    assert rows.count() == 1 and rows.first.is_checked(), (page.inner_text("#speech-rows"),page.inner_text("#speech-summary"))
    page.click("#speech-rows button:text-is('After')")
    page.wait_for_selector("#play.active")
    page.click("#speech-stop")
    page.click("#speech-apply")
    result = save(page)
    assert [m["t0"] for m in result["markers"]] == [.1,.3,2.5]
    assert all(t["clips"][1]["at"] == 48000 for t in result["tracks"])
    page.click("#undo")
    assert len(save(page)["markers"]) == 5
    page.click("#undo")
    assert save(page) == original


def waveform_sync(page):
    # The first and last 18 seconds are quiet. The only shared event is
    # a slate in the middle, with a louder unrelated track soloed.
    n = 42*48000
    frame = 21*48000 + 137
    data = io.BytesIO()
    with wave.open(data, "wb") as audio:
        audio.setparams((1, 2, 48000, 0, "NONE", ""))
        audio.writeframes(bytes(2*frame) + struct.pack("<h", 5000) + bytes(2*(n-frame-1)))
    page.set_input_files("#files", [
        {"name": name + ".wav", "mimeType": "audio/wav", "buffer": data.getvalue()}
        for name in ("Reference", "Recorder")
    ] + [{"name":"Unrelated.wav", "mimeType":"audio/wav", "buffer":fixture()}])
    page.locator("#rows .clip b").nth(1).dblclick()
    page.fill("#clip-title", "Guest pickup")
    page.fill("#clip-position", "0.327")
    page.click("#clip-apply")
    page.locator("#rows .mute").nth(1).click()
    page.locator("#rows .solo").nth(2).click()
    before, pcm, offset = saved_audio(page)
    page.click("#edit-menu summary")
    page.click("#sync-waveforms")
    assert "Guest pickup" in page.locator("#sync-moving option").nth(1).inner_text()
    assert "Guest pickup" in page.locator("#sync-reference option").nth(1).inner_text()
    page.select_option("#sync-reference", "0")
    page.select_option("#sync-moving", "1")
    page.click("#sync-find")
    page.wait_for_selector("#sync-apply:enabled")
    assert "-327.000 ms" in page.inner_text("#sync-notice")
    page.click("#sync-preview")
    page.wait_for_function("document.querySelector('#selection').textContent.includes('19.')")
    page.click("#sync-stop")
    page.click("#sync-apply")
    aligned, output, start = saved_audio(page)
    assert aligned["tracks"][1]["clips"][0]["at"] == 0
    assert aligned["tracks"][1]["mute"] and aligned["tracks"][2]["solo"]
    assert output[start:] == pcm[offset:]
    page.click("#undo")
    assert save(page) == before


def reference_picture(page):
    """Optional STUDIO_TEST_MOVIE, a 24000/1001 fps movie with audio, >=3s."""
    page.click("#picture-toggle")
    page.check("#picture-cache")
    page.set_input_files("#picture-file", os.environ["STUDIO_TEST_MOVIE"])
    ready = """() => {
        const movie=document.querySelector('#picture-movie');
        return movie.readyState >= 2 && !movie.seeking && movie.muted;
    }"""
    page.wait_for_function(ready)
    page.select_option("#picture-fps", "23.976")
    page.fill("#picture-at", "5")
    page.click("#picture-set")
    page.fill("#picture-go", "00:00:02:21")
    page.press("#picture-go", "Enter")
    page.click("#picture-forward")
    page.wait_for_function(ready)
    assert page.inner_text("#picture-code") == "00:00:02:22"
    assert abs(page.eval_on_selector("#picture-movie", "v=>v.currentTime") - 65*1001/24000) < .001
    page.click("#picture-back")
    page.click("#play")
    page.wait_for_function("document.querySelector('#picture-code').textContent.startsWith('00:00:03:')")
    page.click("#stop")
    assert save(page)["tracks"] == []

    load(page, "Cue")
    page.fill("#picture-go", "00:00:02:21")
    page.press("#picture-go", "Enter")
    page.click("#picture-forward")
    assert page.inner_text("#picture-code") == "00:00:02:22"
    page.click("#export")
    page.select_option("#format", "wav")
    page.select_option("#bits", "float")
    page.select_option("#export-rate", "48000")
    page.select_option("#export-channels", "1")
    with page.expect_download() as download:
        page.click("#render button[value=export]")
    wav = download.value.path().read_bytes()
    result = memoryview(wav)[wav.index(b"data")+8:].cast("f")
    assert len(result) == 48000 and abs(result[0] - 6400/32768) < 1e-6
    assert max(map(abs, result[1:])) < 1e-7

    _, data, _ = saved_audio(page)
    reopen(page, data)
    page.click("#picture-toggle")
    page.wait_for_function(ready)
    assert page.input_value("#picture-at") == "5"
    page.fill("#picture-go", "00:00:02:21")
    page.press("#picture-go", "Enter")
    page.click("#edit-menu summary")
    page.click("#shuttle-keys")
    page.keyboard.press("j")
    page.wait_for_function("document.querySelector('#picture-code').textContent.startsWith('00:00:02:0')")
    page.keyboard.press("k")
    page.wait_for_function(ready)
    parked = page.inner_text("#picture-code")
    page.set_input_files("#tab-files", {"name":"Other.wav", "mimeType":"audio/wav", "buffer":fixture()})
    page.wait_for_function("document.querySelectorAll('.doc-tab').length === 2")
    assert page.is_hidden("#picture-controls")
    page.locator(".doc-tab").first.click()
    page.wait_for_function(ready)
    assert page.inner_text("#picture-code") == parked


def live_tail(page):
    # The last input sample excites a room long after the source ends. A
    # pre-fader cache and a live render must sound the same at every sample.
    data = bytearray(fixture())
    struct.pack_into("<h", data, len(data) - 2, 12320)
    page.set_input_files("#files", {"name": "Pulse.wav", "mimeType": "audio/wav", "buffer": bytes(data)})
    page.wait_for_selector("#rows .clip")
    if not page.is_visible("#track-rack"):
        page.click("#inspect")
    page.click("#track-rack")
    page.fill("#room-mix", "25")
    page.fill("#room-decay", "1.8")
    page.click("#rack-done")

    def export():
        page.click("#export")
        page.select_option("#format", "wav")
        page.select_option("#bits", "float")
        page.select_option("#export-rate", "48000")
        page.select_option("#export-channels", "1")
        with page.expect_download() as download:
            page.click("#render button[value=export]")
        wav = download.value.path().read_bytes()
        start = wav.index(b"data") + 8
        return memoryview(wav)[start:].cast("f")

    page.click("#track-freeze")
    page.fill("#freeze-tail", "3")
    page.click("#freeze-start")
    page.wait_for_selector(".row.frozen")
    frozen = export()
    assert len(frozen) == 4 * 48000 and max(frozen[48000:50000]) > .01
    page.click("#track-freeze")
    page.wait_for_selector(".row.frozen", state="detached")
    live = export()
    assert len(live) == len(frozen)
    assert max(abs(x-y) for x,y in zip(frozen, live)) < 1e-5
    page.click("#track-freeze")
    page.fill("#freeze-tail", "1.5")
    page.click("#freeze-only")
    assert len(export()) == 120000
    assert save(page)["tracks"][0]["extraTail"] == 1.5
    page.click("#wave")
    swipe(page, page.locator(".clip.selected"), .12, .54)
    selected = export()
    assert 18000 <= len(selected) <= 23000


def queue_room_tail(page):
    # Check the real WAVs from the render queue. Only substitute the file sink.
    info = page.evaluate("""async () => {
        const {makeTrack} = await import('./session.js');
        const {queueSources,renderItem} = await import('./render-queue.js');
        const {emptyBus,emptyRoute} = await import('./routing.js');
        const samples = new Float32Array(48000);
        samples[47999] = .5;
        const track = makeTrack('Host',[samples]);
        track.route = {...emptyRoute(),sends:[{bus:1,gain:0,pre:true}]};
        const bus = emptyBus(1,true);
        const ctx={tracks:[track],buses:[bus],master:[],markers:[],native:false};
        const results = [];
        let parts;
        window.__TAURI__ = {core:{invoke:async (cmd,args) => {
            if(cmd==='document_begin'){parts=[];return true}
            if(cmd==='document_write')parts.push(args);
            else if(cmd==='document_end' && args.commit){
                const pcm=new Float32Array(await new Blob(parts).arrayBuffer(),44);
                results.push([pcm.length/2, pcm[(47999+1117)*2] || 0]);
            }else throw Error('Unexpected '+cmd);
        }}};
        for(const muted of [false,true]){
            bus.mute=muted;
            for(const source of queueSources(ctx)){
                const preset={format:'wav',depth:'float',rate:48000,channels:2};
                await renderItem({source,preset,name:'Return.wav'},ctx);
            }
        }
        return results;
    }""")
    assert len(info) == 4, info
    for length, sample in info[:2]:
        assert length == 165600 and abs(sample - .125) < .0001, info
    assert info[2:] == [[48000,0],[48000,0]], info


def unreadable_presets(page):
    load(page, "Voice")
    broken = '{"presets":[["Narration",'
    page.evaluate("value => localStorage.setItem('studio.export.v1', value)", broken)
    page.click("#export")
    page.select_option("#format", "wav")
    with page.expect_download() as result:
        page.click("#render button[value=export]")
    assert result.value.path().read_bytes().startswith(b"RIFF")
    assert page.evaluate("localStorage.getItem('studio.export.v1')") == broken
    assert "WAV download requested" in page.inner_text("#message")
    assert "settings" in page.inner_text("#message")
    page.click("#export")
    page.fill("#delivery-name", "New")
    page.click("#delivery-save")
    assert "could not read" in page.inner_text("#delivery-alert").lower()
    assert page.evaluate("localStorage.getItem('studio.export.v1')") == broken
    # A later retry can succeed. Recheck storage even when a preset was
    # visible in the list before a read failure.
    page.evaluate("localStorage.removeItem('studio.export.v1')")
    page.click("#delivery-save")
    assert page.input_value("#delivery-presets") == "New"
    invalid = '{"presets":[["Voice",{}]]}'
    page.evaluate("value => localStorage.setItem('studio.export.v1', value)", invalid)
    page.click("#delivery-remove")
    assert "could not read" in page.inner_text("#delivery-alert").lower()
    assert page.evaluate("localStorage.getItem('studio.export.v1')") == invalid


def render_deliveries(page):
    # Exercise the compatibility mixer alongside the native stream tests.
    page.evaluate("""localStorage.setItem('studio-audio-options', '{"mode":"web"}')""")
    page.reload()
    page.wait_for_function("!!document.querySelector('#files').onchange")
    # Use the real project reader, render graph and WAV encoder. Stand in
    # for the native folder dialog and one failed attempt to write a file.
    page.evaluate("""async () => {
        const {makeTrack, pack} = await import('./session.js');
        const tracks = Array.from({length:6}, (_,i) => {
            const t = makeTrack('Stem ' + (i+1), [new Float32Array(i ? 24000 : 48000).fill((1+i)/100)]);
            t.mute = i === 3;
            return t;
        });
        const markers = [{title:'Intro',kind:1,t0:0,t1:0}, {title:'Outro',kind:1,t0:.4,t1:.4},
                         {title:'Not a chapter',kind:3,t0:.15,t1:.25}];
        const input = document.querySelector('#files'), files = new DataTransfer();
        files.items.add(new File([pack(tracks, markers)], 'Show.asdp'));
        input.files = files.files;
        input.dispatchEvent(new Event('change'));
    }""")
    page.wait_for_function("document.querySelectorAll('#rows .row').length === 6")
    page.evaluate("""() => {
        window.written = {};
        window.attempts = [];
        let name, parts;
        window.__TAURI__ = {core:{invoke:async (cmd, args) => {
            switch (cmd) {
            case 'delivery_folder': return args.close ? null : 'Export';
            case 'document_begin':
                name = args.suggestedName;
                parts = [];
                attempts.push(name);
                if (attempts.length === 5) throw new Error('Simulated disk full');
                if (!args.queued || written[name]) throw new Error('Unexpected overwrite');
                return true;
            case 'document_write': parts.push(args); break;
            case 'document_end': {
                if (!args.commit) return;
                const view = new DataView(await new Blob(parts).arrayBuffer());
                const sample = i => (view.getUint32(44+i*6, true)<<8)/2147483648;
                written[name] = [(view.byteLength-44)/6, sample(1200), sample(16000)];
                break;
            }
            default: throw new Error(cmd);
            }
        }}};
    }""")
    page.click("#media-menu summary")
    page.click("#render-queue")
    page.click("#queue-all")
    page.click("#queue-review")
    assert page.locator(".queue-item").count() == 9
    page.click("#queue-run")
    page.wait_for_function("document.querySelector('#queue-notice').textContent.endsWith('of 9 saved')")
    first = page.evaluate("written")
    assert len(first) == 8 and "Simulated disk full" in page.inner_text("#queue-files"), page.inner_text("#queue-files")
    page.click("#queue-retry")
    page.wait_for_function("document.querySelector('#queue-notice').textContent.endsWith('9 of 9 saved')")
    written, attempts = page.evaluate("[written, attempts]")
    assert len(attempts) == 10 and attempts[4] == attempts[-1]
    assert all(written[k] == v for k, v in first.items())
    assert sorted(v[0] for v in written.values()) == [19200, 28800] + [48000] * 7
    muted = written[attempts[4]]
    # New Desktop mono tracks use the Web Audio equal-power pan law.
    center = 2**-0.5
    assert all(abs(x - .04 * center) < .001 for x in muted[1:]), muted
    assert abs(written[attempts[0]][1] - .17 * center) < .001
    page.click("#queue-close")


def command_guard(page):
    load(page, "Voice")
    page.click("#edit-menu summary")
    page.click("#new-mono")
    page.keyboard.press("Alt+ArrowLeft")
    page.keyboard.press("Alt+ArrowRight")
    page.keyboard.press("Alt+ArrowUp")
    original = save(page)
    for key in ["Alt+Backspace", "Alt+Delete", "Shift+Backspace", "Control+Alt+Delete"]:
        page.keyboard.press(key)
    page.evaluate("""document.body.dispatchEvent(new KeyboardEvent('keydown',
                      {key:'Delete', isComposing:true, bubbles:true}))""")
    assert save(page) == original
    page.click("#wave")
    swipe(page, page.locator(".clip.selected"), .3, .6)
    before = save(page)
    page.keyboard.press("Control+Shift+p")
    page.fill("#command-palette input", "cut without closing the gap")
    assert page.locator(".command-line").count() == 1
    assert "Split Cut" in page.text_content(".command-line")
    page.click(".command-key")
    page.keyboard.press("s")
    assert "Already assigned" in page.text_content("#command-palette p")
    page.keyboard.press("q")
    page.click("#command-palette [data-close]")
    page.click("#marks")
    page.fill("#marker-title", "")
    page.locator("#marker-title").press_sequentially("quick")
    assert page.input_value("#marker-title") == "quick"
    page.keyboard.press("Escape")
    assert save(page) == before
    page.keyboard.press("q")
    a, b = save(page)["tracks"][0]["clips"]
    assert b["at"] > a["at"] + a["frames"]
    page.click("#undo")
    assert save(page) == before


def touch_mix(page):
    data = io.BytesIO()
    with wave.open(data, "wb") as audio:
        audio.setparams((1, 2, 48000, 0, "NONE", ""))
        audio.writeframes(struct.pack("<h", 8200) * 192000)
    page.set_input_files("#files", [
        {"name": name + ".wav", "mimeType": "audio/wav", "buffer": data.getvalue()}
        for name in ["Host", "Guest"]
    ])
    page.locator("#rows .row").nth(1).wait_for()
    if page.locator("#deck").is_hidden():
        page.click("#mixer")
    page.click("#bus-editor")
    page.click("#add-bus")
    page.fill("#bus-list input[type=text]", "Dialogue")
    page.click("#add-room")
    for row in page.locator("#routes .route-row").all():
        row.locator("select[aria-label=Output]").select_option("1")
        row.locator('select[aria-label="Add send"]').select_option("2")
    page.locator('#bus-list [aria-label="Bus gain"]').first.fill("-6.02")
    page.locator("#bus-list .bus-mute").last.click()
    page.click("#bus-play")
    page.wait_for_function("document.querySelector('#bus-list meter').value > .05")
    assert page.locator("#bus-list meter").last.evaluate("m => m.value") == 0
    page.click("#bus-play")
    page.click("#auto-tab")
    page.select_option("#auto-mode", "Touch")
    page.click("#auto-arm")
    page.click("#bus-play")
    page.wait_for_function("document.querySelector('#bus-play').textContent === 'Stop'")
    page.wait_for_timeout(130)  # Let the playhead leave the first sample.
    box = page.locator("#auto-control").bounding_box()
    x, y, width = box["x"], box["y"] + 6, box["width"]
    page.mouse.move(x+width/2, y)
    page.mouse.down()
    page.mouse.move(x+10, y, steps=8)
    page.mouse.move(x+width-10, y, steps=8)
    page.mouse.up()
    page.wait_for_timeout(180)  # Touch returns to the original curve.
    page.click("#bus-play")
    page.click("#bus-apply")
    doc, data, _ = saved_audio(page)
    assert doc["buses"][0]["name"] == "Dialogue"
    assert doc["tracks"][1]["route"]["sends"][0]["bus"] == 2
    line = doc["tracks"][0]["route"]["pan"]
    assert len(line) >= 4 and line[-1][1] == 0
    assert min(p[1] for p in line) < -.8 and max(p[1] for p in line) > .8
    page.click("#undo")
    assert "buses" not in save(page)
    page.click("#redo")
    assert save(page) == doc
    reopen(page, data)
    page.click("#edit-menu summary")
    page.click("#send-editor")
    assert page.locator("#bus-list input[type=text]").first.input_value() == "Dialogue"
    page.click("#bus-cancel")
    assert save(page)["tracks"][0]["route"]["pan"] == line


def render_clip_edges(page):
    # At 48 kHz some integral frame boundaries fall between representable
    # Web Audio timestamps. Check the exact edges, including the hidden handle.
    windows = page.evaluate("""async () => {
        const {graph}=await import('/audio.js');
        const {makeTrack}=await import('/session.js');
        const results=[];
        for(const [at,start,frames] of [[3797,6377,6286],[890,3434,6005]]){
            const pcm=new Float32Array(15000).fill(.8);
            pcm.fill(.4,start,start+frames);
            const t=makeTrack('Trimmed',[pcm]);
            t.clips=[{at,start,frames,curve:[[0,.25],[1,.25]]}];
            const ctx=new OfflineAudioContext(1,pcm.length,48000);
            graph(ctx,[t],0,false,true);
            const audio=(await ctx.startRendering()).getChannelData(0);
            results.push([audio[at-1],audio[at],audio[at+frames-1],audio[at+frames]]);
        }
        return results;
    }""")
    for samples in windows:
        assert all(abs(a-b) < .000001 for a, b in zip(samples, [0, .1, .1, 0])), windows


def routing_levels(page):
    # Compare the actual Web Audio renderer to known amplitudes at the
    # automation landmarks, including pre/post sends and the room delay.
    values = page.evaluate("""async () => {
        const {graph}=await import('./audio.js'),{makeTrack}=await import('./session.js'),{emptyBus,emptyRoute}=await import('./routing.js');
        const a=makeTrack('Test',[new Float32Array(48000).fill(.25)]);
        a.audacityMix=true;a.gain=-6.0206;a.route={...emptyRoute(),output:1,sends:[{bus:2,pre:true,gain:-6.0206}]};
        const main=emptyBus(3),bus={...emptyBus(1),gain:-6.0206,output:3},room={...emptyBus(2),mute:true};
        async function read(samples){
          const ctx=new OfflineAudioContext(2,48000,48000);graph(ctx,[a,a],0,false,false,48000,[],0,[main,bus,room]);
          const b=await ctx.startRendering();
          return samples.map(([c,i])=>b.getChannelData(c)[i]);
        }
        const vals=await read([[0,0]]);
        room.mute=false;vals.push(...await read([[1,0]]));
        room.solo=true;vals.push(...await read([[1,0]]));
        room.solo=false;a.route.sends[0].pre=false;a.route.pan=[[0,-1],[.5,1]];a.route.trim=[[0,0],[.5,-6.0206]];
        vals.push(...await read([[0,0],[1,0],[0,24000],[1,24000]]));
        room.solo=true;room.room={mix:1,decay:1.5};vals.push(...await read([[0,1116],[0,1117]]));
        return vals;
    }""")
    expected = [.125, .375, .25, .25, 0, 0, .125, 0, .03125]
    assert len(values) == len(expected)
    assert all(abs(a-b) < .0001 for a, b in zip(values, expected)), values


def reopen_without_extension(page):
    # Older versions on GTK accepted a project name without its suffix.
    load(page, "Interview", "Room")
    with page.expect_download() as result:
        page.click("#save")
    original = result.value.path().read_bytes()
    page.reload()
    page.wait_for_function("!!document.querySelector('#files').onchange")
    page.set_input_files("#files", {
        "name": "Interview v1.2", "mimeType": "application/octet-stream", "buffer": original
    })
    page.wait_for_function("document.querySelectorAll('#rows .row').length === 2")
    with page.expect_download() as result:
        page.click("#save")
    assert result.value.path().read_bytes() == original


def save_before_reopen(page):
    load(page, "Guide")
    with page.expect_download() as result:
        page.click("#save")
    previous = result.value.path().read_bytes()
    page.click("#rows .mute")
    # Replacing the selected file in the native save dialog invalidates
    # the handle WebKit got when Import opened its picker.
    page.evaluate("""() => {
        window.__TAURI__ = {core:{invoke:async (cmd, args) => {
            if(cmd==='document_begin')return true;
            if(cmd==='document_end'&&args.commit)window.replaced=true;
        }}};
        const slice = File.prototype.slice;
        File.prototype.slice = function(...args) {
            if(window.replaced)throw new DOMException('File replaced','NotReadableError');
            return slice.apply(this,args);
        };
    }""")
    page.set_input_files("#files", {
        "name": "Studio.asdp", "mimeType": "application/octet-stream", "buffer": previous
    })
    page.click("#save-before")
    page.wait_for_function("document.querySelector('#message').textContent.includes('Current session kept')")
    assert "●" not in page.locator("#session").text_content()
    page.evaluate("delete window.__TAURI__")
    assert save(page)["tracks"][0]["mute"]


def rename(page):
    load(page, "Piano", "Room")
    page.click("#rows .row:first-child .fx")
    page.fill("#controls input[type=text]", "Close mic")
    # Switching rows fires pointerdown before the old input's change event.
    page.click("#rows .row:nth-child(2) .name")
    names = ["Close mic", "Room"]
    for selector in ("#rows .name", "#rows .clip b", "#deck .strip-name"):
        assert page.locator(selector).all_text_contents() == names, selector
    assert [track["name"] for track in save(page)["tracks"]] == names
    page.click("#undo")
    assert page.locator("#rows .name").all_text_contents() == ["Piano", "Room"]


def close_after_rename(page):
    # Supply just the window bridge. Keep the real project change tracking,
    # file serialization, keyboard handling and save-before-close dialog.
    page.add_init_script("""{
        const win = {
            onCloseRequested(cb) {
                window.tryClose = () => cb({preventDefault() {window.prevented = true}});
            },
            destroy() {window.exited = true}
        };
        window.__TAURI__ = {window:{getCurrentWindow:()=>win},core:{invoke: async cmd=>{
            if(cmd==='document_begin')return !window.cancelSave;
            return false;
        }}};
    }""")
    page.reload()
    page.wait_for_function("!!window.tryClose")
    load(page, "Guide")
    page.click("#rows .fx")
    field = page.locator("#controls input[type=text]")
    field.fill("Piano")
    field.press("Control+s")
    page.wait_for_function("document.querySelector('#message').textContent === 'Project saved'")
    assert page.locator("#rows .name").text_content() == "Piano"
    field.fill("Piano left")
    page.evaluate("() => {window.cancelSave=true;window.done=tryClose()}")
    page.click("#save-before")
    page.evaluate("window.done")
    assert page.evaluate("!!window.prevented && !window.exited")
    assert page.locator("#rows .name").text_content() == "Piano left"
    assert "●" in page.locator("#session").text_content()
    page.evaluate("() => {window.cancelSave=false;window.done=tryClose()}")
    page.click("#save-before")
    page.evaluate("window.done")
    assert page.evaluate("!!window.exited")


def drag(page):
    load(page, "Interview")
    original = save(page)
    page.click("#rows .mute")
    page.click("#undo")
    for case in ("boundary", "Escape", "cancel", "slip", "return", "move"):
        bounds = page.locator("#rows .clip").bounding_box()
        x = bounds["x"] + bounds["width"] * 0.5
        y = bounds["y"] + bounds["height"] * 0.6
        page.keyboard.down("Alt")
        if case == "slip":
            page.keyboard.down("Shift")
        page.mouse.move(x, y)
        page.mouse.down()
        page.mouse.move(x + (-70 if case == "boundary" else 70), y, steps=5)
        if case == "Escape":
            page.keyboard.press("Escape")
        elif case == "cancel":
            page.dispatch_event("#world", "pointercancel", {"pointerId": 1})
        elif case == "return":
            page.mouse.move(x, y, steps=3)
        page.mouse.up()
        if case == "slip":
            page.keyboard.up("Shift")
        page.keyboard.up("Alt")
        if case != "move":
            assert page.is_enabled("#redo"), case
            assert not page.text_content("#session").startswith("●"), case
            assert save(page) == original, case
    moved = save(page)
    assert moved["tracks"][0]["clips"][0]["at"] > 0
    page.click("#undo")
    assert save(page) == original
    page.click("#redo")
    assert save(page) == moved


def recover_recording(page):
    # Real MediaRecorder and download events, with an in-memory input and
    # no microphone permission, speaker connection or external service.
    page.evaluate("""() => {
        const decode = OfflineAudioContext.prototype.decodeAudioData;
        OfflineAudioContext.prototype.decodeAudioData = async function(...args) {
            if (!window.verifyCopy) throw Error('Simulated decode failure');
            return decode.apply(this, args);
        };
        Object.defineProperty(navigator.mediaDevices, 'getUserMedia', {value: async () => {
            const ac = window.inputContext = new AudioContext();
            const destination = ac.createMediaStreamDestination();
            const source = ac.createOscillator();
            source.connect(destination);
            source.start();
            await ac.resume();
            return destination.stream;
        }});
        window.canClose = () => window.dispatchEvent(new Event('beforeunload', {cancelable:true}));
    }""")
    page.click("#rec")
    page.wait_for_function("window.inputContext?.currentTime > .5")
    page.click("#stop")
    page.wait_for_selector("#unreadable-take[open]")
    page.evaluate("inputContext.close()")
    assert not page.evaluate("canClose()")
    page.click("#unreadable-take [value=discard]")
    page.click("#confirm button:not(.primary)")
    copies = []
    for action in ("#confirm button:not(.primary)", "#yes"):
        with page.expect_download() as result:
            page.click("#unreadable-take [value=save]")
        copies.append(result.value.path().read_bytes())
        assert not page.evaluate("canClose()")
        page.click(action)
    page.wait_for_function("!document.querySelector('header').inert")
    assert page.evaluate("canClose()")
    assert copies[0] == copies[1]
    assert page.evaluate("""async data => {
        window.verifyCopy = true;
        const bytes = Uint8Array.from(atob(data), c => c.charCodeAt(0));
        const ctx = new OfflineAudioContext(2, 1, 48000);
        const audio = await ctx.decodeAudioData(bytes.buffer);
        return audio.duration > .2 && audio.getChannelData(0).some(x => Math.abs(x) > .1);
    }""", base64.b64encode(copies[0]).decode())


def slow_save(page):
    load(page, "Room")
    page.click("#play")
    page.wait_for_selector("#play.active")
    # Hold the first file write until actual Web Audio playback has ended.
    page.evaluate("""() => {
        window.__TAURI__ = {core: {invoke: async (command, args) => {
            if (command === 'document_begin') return true;
            if (command === 'document_write' && !window.resumeSave)
                await new Promise(resolve => window.resumeSave = resolve);
            if (command === 'document_end') window.committed = args.commit;
        }}};
    }""")
    page.click("#save")
    page.wait_for_function("window.resumeSave && !document.querySelector('#play.active')")
    assert page.locator("#deck").evaluate("deck => deck.inert")
    page.evaluate("window.resumeSave()")
    page.wait_for_function("window.committed && !document.querySelector('#deck').inert")
    page.click("#deck .mute")
    assert page.text_content("#session").startswith("●")


def spectral_preview(page):
    # Delay just the worker response to control the order of Stop and
    # completion. desktop_review.py checks the actual STFT and sample values.
    load(page, "Speech")
    page.evaluate("""() => {
        window.starts = 0;
        const start = AudioBufferSourceNode.prototype.start;
        AudioBufferSourceNode.prototype.start = function(...args) {
            ++window.starts;
            return start.apply(this,args);
        };
        window.__TAURI__ = {core:{invoke:async (command, packet) => {
            if (command !== "engine_job") throw Error("unexpected job");
            const offset = 4 + new DataView(packet.buffer).getUint32(0,true);
            const raw = packet.slice(offset);
            const json = new TextEncoder().encode(JSON.stringify({changed:1}));
            const result = new Uint8Array(8 + json.length + raw.length);
            new DataView(result.buffer).setUint32(0,json.length,true);
            result.set(json,4);
            new DataView(result.buffer).setUint32(4 + json.length,raw.length,true);
            result.set(raw,8 + json.length);
            await new Promise(resolve => window.release = resolve);
            window.release = null;
            return result.buffer;
        }}};
        document.querySelectorAll('.engine').forEach(el => el.hidden=false);
    }""")
    page.click("#spectrum")
    page.click(".spx-paint")
    page.click(".spx-view")
    for action in ["stop", "listen", "cancel"]:
        page.click(".spx-solo")
        page.wait_for_function("!!window.release")
        if action != "listen":
            page.click(".spx-" + action)
        page.evaluate("window.release()")
        if action == "cancel":
            page.wait_for_selector(".spx", state="detached")
            break
        page.wait_for_function("!document.querySelector('.spx-solo').disabled")
        if action == "stop":
            assert page.evaluate("window.starts") == 0
            assert "stopped" in page.text_content(".spx-status").lower()
        else:
            page.wait_for_function("window.starts === 1")
            if page.is_enabled(".spx-stop"):
                page.click(".spx-stop")
    assert page.evaluate("window.starts") == 1


def audition(page):
    # Stub only the provider transport. Decode and play the WAV through the
    # real, muted Web Audio graph, with the first download released last.
    page.evaluate("""wav => {
        const samples = Uint8Array.from(atob(wav), c => c.charCodeAt(0));
        window.__TAURI__ = {core:{invoke:async (cmd, {method, url})=>{
            if (cmd === 'provider_audio') {
                if (url.endsWith('slow.wav')) await new Promise(r => window.release = r);
                return samples.slice().buffer;
            }
            if (method === 'connect') return {tools:[{name:'audio-create',inputSchema:{type:'object'}}]};
            if (method === 'tools/call') return {structuredContent:{
                clips:[{id:'take', title:'Demo', status:'complete'}],
                audio_url:'https://fixture.invalid/slow.wav'
            }};
            throw Error('Unexpected test request');
        }}};
        document.querySelector('#services').hidden = false;
    }""", base64.b64encode(fixture()).decode())
    page.click("#services")
    page.click("#service-list .service:first-child button")
    page.click(".pv-tool")
    page.click(".pv-run")
    row = page.locator(".pv-track")
    song = page.locator(".song")
    row.get_by_text("Preview", exact=True).click()
    page.wait_for_function("!!window.release")
    song.get_by_text("Listen", exact=True).click()
    song.get_by_text("Playing", exact=True).wait_for()
    page.evaluate("window.release()")
    song.get_by_text("Listen", exact=True).wait_for()
    assert row.get_by_text("Preview", exact=True).is_visible()
    song.get_by_text("Listen", exact=True).click()
    song.get_by_text("Playing", exact=True).wait_for()
    song.get_by_text("Stop", exact=True).click()
    assert song.get_by_text("Listen", exact=True).is_visible()


if __name__ == "__main__":
    assets = Path(__file__).resolve().parents[1] / "ui"
    handler = functools.partial(Assets, directory=str(assets))
    # Chromium opens several connections as it loads the module graph.
    ThreadingHTTPServer.request_queue_size = 128
    with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server, sync_playwright() as pw:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            channel = "chrome" if "--chrome" in sys.argv else None
            browser = pw.chromium.launch(channel=channel, args=["--mute-audio"])
            checks = (rename, close_after_rename, drag, slow_save, audition, spectral_preview,
                          reopen_without_extension, save_before_reopen, recover_recording,
                          multichannel_take, punch_and_comp, click_monitor, targeted_split, render_clip_edges, unreadable_presets,
                          command_guard, touch_mix, routing_levels, split_cut_overlap, paired_transitions, render_deliveries, live_tail, queue_room_tail, reusable_tracks, waveform_cue_edits, waveform_sync, speech_edits, document_tabs, paste_passage, paste_clip_effects)
            if os.environ.get("STUDIO_TEST_MOVIE"):
                checks += (reference_picture,)
            requested = set(sys.argv[1:]) - {"--chrome"}
            unknown = requested - {check.__name__ for check in checks}
            if unknown:
                raise SystemExit(f"Unknown interaction checks: {sorted(unknown)}")
            for check in checks:
                if requested and check.__name__ not in requested:
                    continue
                errors = []
                tab = browser.new_page(viewport={"width": 1440, "height": 960})
                tab.set_default_timeout(10000)
                tab.on("pageerror", errors.append)
                tab.on("requestfailed", lambda r: errors.append((r.url, r.failure)))
                tab.goto(f"http://127.0.0.1:{server.server_port}/")
                assert not errors, errors
                tab.wait_for_function("!!document.querySelector('#files').onchange")
                check(tab)
                assert not errors, errors
                tab.close()
                print(f"PASS {check.__name__}")
            browser.close()
        finally:
            server.shutdown()
