"""Optional desktop UI checks using real Chromium pointer and focus events."""
import base64
import functools
import io
import json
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
    with page.expect_download() as result:
        page.click("#save")
    data = result.value.path().read_bytes()
    assert data[:4] == b"ASDP"
    return json.loads(data[8:8 + struct.unpack_from("<I", data, 4)[0]])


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
            for check in (rename, close_after_rename, drag, slow_save, audition,
                          reopen_without_extension, save_before_reopen, recover_recording):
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
