"""Offline signal and workflow checks for the Mac and portable audio helpers."""
from contextlib import chdir
import errno
import hashlib
from io import BytesIO
import json
import os
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import numpy as np
import soundfile as sf

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "stems"))
import comfy_audio
import studio_audio
import studio_models
from enhance import denoise, enhance, reduce_wind, remove_room
from peak_repair import repair
from signal_tools import resample, chunked
from timing import Attack, nearest_grid, tempo_guess, timing_map, warp


def ignore(*args):
    pass


class IdentitySpeech:
    """Four-hop latency like the shipping streaming speech models."""
    def __init__(self):
        self.frames = [np.zeros((1, 1, 481, 2), np.float32)] * 4

    def get_modelmeta(self):
        return SimpleNamespace(custom_metadata_map={
            "state_size": "3", "erb_norm_init": "1,2", "spec_norm_init": "3"})

    def run(self, _, inputs):
        np.testing.assert_array_equal(inputs["state_in"], [1, 2, 3])
        self.frames.append(inputs["spec"])
        return self.frames.pop(0), inputs["state_in"]


class AudioTests(unittest.TestCase):
    def test_non_integer_conversion_uses_source_phase_and_rejects_aliases(self):
        for src, dst in [(44100, 48000), (48000, 22050), (47999, 44100), (32000, 48000)]:
            x = np.sin(2*np.pi*3300*np.arange(src)/src).astype("f")
            y = resample(x[None], src, dst)[0]
            self.assertEqual(len(y), dst)
            ideal = np.sin(2*np.pi*3300*np.arange(dst)/dst)
            self.assertLess(np.std((y-ideal)[80:-80]), .00015)
        x = np.cos(2*np.pi*15000*np.arange(48000)/48000).astype("f")
        self.assertLess(np.std(resample(x[None], 48000, 16000)[0, 64:-64]), .001)

    def test_speech_delay_partial_hop_and_dry_signal(self):
        rng = np.random.default_rng(51)
        for frames in [1, 479, 480, 481, 7683]:
            x = rng.uniform(-.7, .7, frames).astype("f")
            y = denoise(x, IdentitySpeech(), ignore)
            np.testing.assert_allclose(x, y, atol=4e-7)
        x = np.stack([x, x])
        np.testing.assert_allclose(enhance(x, 96000, "speech", IdentitySpeech(), .65, 0, 0, ignore), x, atol=5e-7)
        np.testing.assert_array_equal(enhance(x, 44100, "speech", None, 0, 0, 0, ignore), x)

    def test_overlapping_windows_write_every_sample_once(self):
        for n in (1, 3000, 3001, 5000, 5001, 9999):
            x = np.ones((2, n), "f")
            values = []

            def effect(block, progress):
                progress(.1)
                progress(1)
                return block.copy()
            last = 0
            for start, block in chunked(x, 1000, effect, values.append, seconds=3):
                self.assertEqual(start, last)
                np.testing.assert_array_equal(block, x[:, start:start+block.shape[1]])
                last += block.shape[1]
            self.assertEqual(values, sorted(values))
            self.assertEqual(values[-1], 1)
            self.assertEqual(last, n)

    def test_rumble_and_delayed_reflections(self):
        t = np.arange(96000) / 48000
        wind = (.26*np.sin(2*np.pi*36*t)).astype("f")
        self.assertLess(np.std(reduce_wind(wind, .95)), .15*np.std(wind))
        rng = np.random.default_rng(321)
        dry = np.zeros(len(t), "f")
        dry[::5] = rng.normal(0, .15, len(t)//5)
        room = dry.copy()
        room[3840:] += dry[:-3840]*.6
        y = remove_room(room, .9)
        self.assertLess(np.std(y-dry), .7*np.std(room-dry))

    def test_repair_learns_from_clean_peaks_and_does_not_flatten_unrelated_audio(self):
        t = np.arange(48000)/48000
        x = (np.sin(2*np.pi*900*t)*(.83+.27*np.sin(2*np.pi*2*t))).astype("f")
        clipped = np.clip(x, -.95, .95)
        y, n, learned = repair(clipped, 48000, .95, 1)
        self.assertGreater(n, 100)
        self.assertGreater(learned, n/2)
        self.assertLess(np.std(x-y), .2*np.std(x-clipped))
        np.testing.assert_array_equal(y[abs(clipped)<.95], x[abs(clipped)<.95])
        square = np.zeros(256, "f")
        square[96:128] = 1
        for intact in (np.cos(2*np.pi*15*t).astype("f"), square):
            y, n, _ = repair(intact, 48000, .95, 1)
            np.testing.assert_array_equal(intact, y)
            self.assertEqual(n, 0)

    def test_repair_keeps_unaffected_levels_and_reports_float_peak(self):
        rate = 8000
        span = rate*12
        x = np.full((2, span+260), .045, "f")
        x[0, 8:20] = [.2, .5, .77, .91, .97, .97, .97, .97, .91, .77, .5, .2]
        x[0, span+20:span+32] = [-.2, -.3, -.5, -.9, -.97, -.97, -.97, -.97, -.9, -.5, -.3, -.2]
        x[1] = .15
        with tempfile.TemporaryDirectory() as tmp, chdir(tmp):
            for planar in (True, False):
                results = []
                for frames in (span, x.shape[1]):
                    source = x[:, :frames]
                    (source if planar else source.T).tofile("mix.f32")
                    req = dict(tool="repair", frames=frames, rate=rate, channels=[2],
                               fadeIn=True, fadeOut=True, planar=planar)
                    report = studio_audio.process(req, Path(tmp), None)
                    data = np.fromfile("part-0.f32", dtype="<f4")
                    y = data.reshape(2, -1) if planar else data.reshape(-1, 2).T
                    intact = abs(source) < .95
                    np.testing.assert_array_equal(y[intact], source[intact])
                    self.assertEqual(report["repaired"], 1 if frames == span else 2)
                    self.assertGreater(report["peakDBFS"], 0)
                    self.assertAlmostEqual(report["peakDBFS"], 20*np.log10(float(abs(y).max())))
                    results.append(y)
                np.testing.assert_array_equal(results[0], results[1][:, :span])

    def test_peak_crossing_window_join_uses_one_predictor(self):
        rate = 48000
        span = rate*12
        x = np.zeros((2, span+260), "f")
        # The first window has enough clean training examples. The second
        # must use interpolation, so splicing two predictions is detectable.
        t = np.arange(span-1000)/rate
        x[0, :len(t)] = .8*np.sin(2*np.pi*900*t)
        wave = 1.04*np.cos(2*np.pi*900*(np.arange(-27, 27)+.5)/rate)
        x[0, span-27:span+27] = np.clip(wave, -.97, .97)
        x[1] = -x[0]
        y = np.empty_like(x)
        summary = {}
        with patch.object(studio_audio, "report"):
            studio_audio.fix_peaks(x, y, rate, dict(threshold=.97), summary)
        self.assertEqual((summary["repaired"], summary["learned"]), (2, 2))
        for original, actual in zip(x, y):
            expected, _, _ = repair(original, rate, .97, 1)
            np.testing.assert_array_equal(actual, expected)

    def test_grid_strength_swing_selection_offset_and_reference(self):
        hits = [Attack(i, 1) for i in [1200, 3600, 9200, 12200]]
        settings = dict(start=.125, bpm=120, amount=.5, swing=50, division=8, window=70)
        grid = timing_map(hits, 16000, 8000, settings)
        self.assertEqual(grid[1:4], [(1200, 1100), (3600, 3600), (9200, 9100)])
        first = timing_map(hits, 16000, 8000, dict(settings, anchor="first"))
        self.assertEqual(first[1], (1200, 1200))
        ref = timing_map(hits, 16000, 8000, settings, [Attack(1300, 1), Attack(9100, 1)])
        self.assertEqual(ref[1:4], [(1200, 1250), (3600, 3600), (9200, 9150)])
        self.assertEqual(nearest_grid(2350, 2000, 0, .6), 2400)
        self.assertIsNone(tempo_guess(hits[:2], 8000, 120))
        self.assertEqual(tempo_guess([Attack(i*4000, 1) for i in range(14)], 8000, 120), 120)

    def test_attacks_are_not_duplicated_and_linked_tracks_stay_in_phase(self):
        x = np.zeros((2, 96000), "f")
        x[:, 24000:24060] = .9
        x[:, 47000:47060] = .9
        x[1] *= -1
        y = np.full_like(x, np.nan)
        z = y.copy()
        warp([x, x*.5], [y, z], [(0, 0), (24000, 25000), (47000, 48000), (95999, 95999)], 48000, ignore)
        expected = np.zeros_like(x)
        expected[:, 25000:25060] = x[:, 24000:24060]
        expected[:, 48000:48060] = x[:, 47000:47060]
        np.testing.assert_array_equal(y, expected)
        np.testing.assert_array_equal(z, expected*.5)

    def test_warp_preserves_pitch(self):
        x = np.sin(2*np.pi*440*np.arange(96000)/48000).astype("f")[None]
        y = np.full_like(x, np.nan)
        warp([x], [y], [(0, 0), (24000, 25500), (47000, 45000), (95999, 95999)], 48000, ignore)
        for a, b in [(0, 25500), (25500, 45000), (45000, 96000)]:
            spectrum = np.fft.rfft(y[0, a:b] * np.hanning(b-a), 48000)
            self.assertEqual(abs(spectrum).argmax(), 440)
            self.assertGreater(np.std(y[0, a:b]), .68)

    def test_bad_model_never_replaces_existing_file(self):
        with tempfile.TemporaryDirectory() as tmp, chdir(tmp):
            target = Path("existing.onnx")
            target.write_bytes(b"original")
            digest = hashlib.sha256(b"new").hexdigest()
            with patch.object(studio_models.urllib.request, "urlopen", return_value=BytesIO(b"truncated")):
                with self.assertRaisesRegex(ValueError, "catalog"):
                    studio_models.fetch(Path.cwd(), target.name, "unused", digest, "test", 3)
            self.assertEqual(target.read_bytes(), b"original")
            self.assertFalse(list(Path.cwd().glob("*.partial")))

    def test_download_stages_in_cache_and_keeps_previous_model_on_disk_error(self):
        with tempfile.TemporaryDirectory() as tmp, chdir(tmp), \
                patch.dict(os.environ, STUDIO_MODEL_PARTIAL=".job.partial"):
            cache = Path("cache")
            cache.mkdir()
            target = cache / "voice.onnx"
            target.write_bytes(b"old")
            staged = cache / ".job.partial"
            digest = hashlib.sha256(b"new").hexdigest()

            def progress(stage, fraction=0):
                if fraction:
                    self.assertTrue(staged.exists())
                    self.assertFalse(Path("download.partial").exists())
                    self.assertEqual(target.read_bytes(), b"old")

            def fetch():
                return studio_models.fetch(cache, target.name, "unused", digest, "test", 3, progress)

            with patch.object(studio_models.urllib.request, "urlopen", side_effect=[BytesIO(b"new"), BytesIO(b"new")]) as net:
                with patch.object(studio_models.shutil, "disk_usage", return_value=SimpleNamespace(free=12)) as space:
                    with self.assertRaisesRegex(ValueError, "Free at least"):
                        fetch()
                    space.assert_called_once_with(cache)
                    net.assert_not_called()
                with patch.object(Path, "replace", side_effect=OSError(errno.ENOSPC, "disk full")):
                    with self.assertRaisesRegex(ValueError, "Not enough space"):
                        fetch()
                self.assertFalse(staged.exists())
                self.assertEqual(target.read_bytes(), b"old")
                self.assertEqual(fetch(), target)
                self.assertEqual(target.read_bytes(), b"new")
                self.assertFalse(staged.exists())

    def test_workflow_streams_float_wav_with_exact_size_in_both_layouts(self):
        # Include values beyond full scale, a partial final block and a
        # strided mono view from the interleaved desktop transport.
        stereo = np.random.default_rng(42).uniform(-1.3, 1.3, (2, 65539)).astype("f")
        desktop = stereo.T.copy().T
        for original in (stereo, desktop, stereo[:1], desktop[:1]):
            stream, size = comfy_audio._upload(original, 44100, "take.wav", "test")
            blocks = list(stream)
            self.assertLessEqual(max(map(len, blocks)), 256 * 1024)
            body = b"".join(blocks)
            self.assertEqual(len(body), size)
            headers, wav = body.split(b"\r\n\r\n", 1)
            self.assertIn(b'filename="take.wav"', headers)
            self.assertTrue(wav.endswith(b"\r\n--test--\r\n"))
            decoded, rate = sf.read(BytesIO(wav.removesuffix(b"\r\n--test--\r\n")), dtype="float32", always_2d=True)
            self.assertEqual(rate, 44100)
            np.testing.assert_array_equal(decoded.T, original)

    def test_workflow_blends_only_one_output_at_the_requested_strength(self):
        base = np.linspace(-.5, .6, 260, dtype="f").reshape(2, -1)
        effect = np.flip(base, axis=0).copy()
        settings = dict(tool="workflow", frames=base.shape[1], rate=48000, channels=[2])
        # A recording Mock keeps the memory-mapped input alive in its call
        # history. Windows then refuses to rewrite mix.f32 for the next layout.
        def render(audio, rate, document, port, report):
            np.testing.assert_array_equal(audio, base)
            self.assertEqual(rate, settings["rate"])
            return effect

        with tempfile.TemporaryDirectory() as tmp, chdir(tmp), patch.object(comfy_audio, "process", render):
            for planar in (True, False):
                (base if planar else base.T).tofile("mix.f32")
                for amount in (0, .25, 1):
                    result = studio_audio.process(dict(settings, planar=planar, amount=amount), Path(tmp), None)
                    data = np.fromfile("part-0.f32", dtype="<f4")
                    actual = data.reshape(2, -1) if planar else data.reshape(-1, 2).T
                    expected = effect if amount == 1 else base + amount * (effect - base)
                    np.testing.assert_array_equal(actual, expected)
                    self.assertEqual(result["changed"], amount != 0)

    def test_comfy_workflow_injects_only_the_requested_audio_and_requires_same_duration(self):
        doc = {"1": {"class_type": "LoadAudio", "inputs": {"audio": "old.wav"}},
               "2": {"class_type": "SaveAudioAdvanced", "inputs": {"audio": ["1", 0], "format": "flac"}}}
        with self.assertRaisesRegex(ValueError, "API"):
            comfy_audio.prepare('{"nodes":[]}', "x", "p")
        flow, outputs = comfy_audio.prepare(json.dumps(doc), "take.wav", "Studio-test")
        sink = outputs[0][0]
        self.assertEqual(flow["1"]["inputs"]["audio"], "take.wav")
        self.assertEqual(flow[sink]["inputs"]["audio"], ["1", 0])
        self.assertEqual(flow[sink]["inputs"]["filename_prefix"], "Studio-test")
        data = BytesIO()
        sf.write(data, np.zeros(7000, "f"), 8000, format="FLAC")

        def server(port, method, route, *args, **kwargs):
            if route == "/upload/image":
                return b'{"name":"Studio-test.wav"}'
            if route == "/prompt":
                return b'{"prompt_id":"test"}'
            if route == "/history/test":
                return b'{"test":{"outputs":{"2":{"audio":[{"filename":"Studio-test_1.flac"}]}}}}'
            self.assertTrue(route.startswith("/view?"))
            return data.getvalue()
        with patch.object(comfy_audio, "request", server), patch.object(comfy_audio, "uuid4", return_value=SimpleNamespace(hex="test")):
            with self.assertRaisesRegex(ValueError, "duration"):
                comfy_audio.process(np.zeros((1, 8000), "f"), 8000, json.dumps(doc), 8188, ignore)
        doc["2"]["inputs"]["format"] = "mp3"
        with self.assertRaisesRegex(ValueError, "FLAC"):
            comfy_audio.prepare(json.dumps(doc), "x", "p")

    def test_disconnected_workflow_never_sends_the_selection(self):
        doc = {"1": {"class_type": "LoadAudio", "inputs": {"audio": "old.wav"}},
               "2": {"class_type": "SaveAudio", "inputs": {"audio": ["3", 0]}},
               "3": {"class_type": "Other", "inputs": {"audio": ["3", 0]}}}
        with patch.object(comfy_audio, "request") as server, self.assertRaisesRegex(ValueError, "Connect Load Audio"):
            comfy_audio.process(np.zeros((1, 8000), "f"), 8000, json.dumps(doc), 8188, ignore)
        server.assert_not_called()

    def test_multiple_outputs_keep_names_channels_and_edges_and_require_every_part(self):
        example = Path(__file__).resolve().parents[2] / "website/assets/restore/comfyui-split-channels.json"
        document = example.read_text()
        frames = 8000
        settings = dict(tool="workflow", workflow=document, frames=frames, rate=8000, channels=[2],
                        outputCount=2, amount=.2, fadeIn=True, fadeOut=True)
        saved = {"4": {"audio": [{"filename": "Studio-test-02_1.flac"}]},
                 "3": {"audio": [{"filename": "Studio-test-01_1.flac"}]}}

        def server(port, method, route, *args, **kwargs):
            if route == "/upload/image":
                return b'{"name":"Studio-test.wav"}'
            if route == "/prompt":
                return b'{"prompt_id":"job"}'
            if route == "/history/job":
                return json.dumps({"job": {"outputs": saved}}).encode()
            self.assertTrue(route.startswith("/view?"))
            data = BytesIO()
            audio = np.full(frames, .25, "f") if "-01_" in route else np.full((frames, 2), [-.5, .5], "f")
            sf.write(data, audio, 8000, format="FLAC")
            return data.getvalue()

        with tempfile.TemporaryDirectory() as tmp, chdir(tmp), patch.object(comfy_audio, "request", server), \
                patch.object(comfy_audio, "uuid4", return_value=SimpleNamespace(hex="test")):
            np.zeros((frames, 2), "f").tofile("mix.f32")
            result = studio_audio.process(settings, Path(tmp), None)
            self.assertTrue(result["changed"])
            self.assertEqual(result["stemNames"], ["Left channel", "Right channel"])
            self.assertEqual(result["stemChannels"], [1, 2])
            np.testing.assert_array_equal(np.fromfile("part-0.f32", "f"), .25)
            np.testing.assert_array_equal(np.fromfile("part-1.f32", "f").reshape(-1, 2),
                                          np.full((frames, 2), [-.5, .5], "f"))
            del saved["4"]
            with self.assertRaisesRegex(ValueError, "Right channel"):
                studio_audio.process(settings, Path(tmp), None)
        doc = json.loads(document)
        doc["4"]["inputs"]["audio"] = ["unknown", 0]
        with self.assertRaisesRegex(ValueError, "Connect Load Audio"):
            comfy_audio.prepare(json.dumps(doc), "test.wav", "test")
        with patch.object(comfy_audio, "request") as sent, self.assertRaisesRegex(ValueError, "number of outputs"):
            comfy_audio.process(np.zeros((2, frames), "f"), 8000, document, 8188, ignore)
        sent.assert_not_called()


if __name__ == "__main__":
    unittest.main()
