"""Offline tests for the portable worker. No network access or model required."""
import hashlib
from contextlib import chdir
from pathlib import Path
from types import SimpleNamespace
import sys
import tempfile
import unittest
from unittest.mock import patch
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "stems"))
import separate
from network import Graph, h, value
import worker
import studio_models


class WorkerTests(unittest.TestCase):
    def test_six_stems_check_job_volume_before_download_and_after_setup(self):
        # A minute of stereo fits four 32-bit stems here, but not six.
        small = SimpleNamespace(free=120_000_000)
        large = SimpleNamespace(free=300_000_000)
        with tempfile.TemporaryDirectory() as tmp, chdir(tmp), \
                patch.dict(worker.os.environ, STUDIO_STEM_CACHE=str(Path(tmp) / "cache")), \
                patch.object(sys, "argv", ["studio-stems", "six", "cpu", str(60 * 48000)]), \
                patch.object(worker, "model") as download, patch.object(worker, "runtime"), \
                patch.object(worker, "load") as load, \
                patch("shutil.disk_usage", side_effect=[small, large, small]) as disk:
            with Path("mix.f32").open("wb") as source:
                source.truncate(60 * 48000 * 8)
            with self.assertRaisesRegex(ValueError, "temporary"):
                worker.main()
            download.assert_not_called()
            with self.assertRaisesRegex(ValueError, "temporary"):
                worker.main()
            self.assertEqual(download.call_count, 1)
            load.assert_not_called()
            # Windows can report the same temp directory by its short or long name.
            self.assertEqual(disk.call_count, 3)
            for call in disk.call_args_list:
                self.assertTrue(Path(call.args[0]).samefile(tmp), call)

    def test_batched_cpu_attention_keeps_full_cross_track_context(self):
        import onnxruntime as ort

        rng = np.random.default_rng(123)
        for six in (False, True):
            graph = Graph({}, six, cpu=True)
            width = graph.width // 8
            q, k, v = [rng.standard_normal((1, 8, n, width), dtype=np.float32) for n in (12, 20, 20)]
            scores = (q / np.sqrt(width)) @ k.swapaxes(-1, -2)
            weights = np.exp(scores - scores.max(axis=-1, keepdims=True))
            expected = (weights / weights.sum(axis=-1, keepdims=True)) @ v
            output = graph.scaled_attention("q", "k", "v")
            inputs = {"q": q, "k": k, "v": v}
            net = h.make_graph(graph.nodes, "Attention", [value(n, a.shape) for n, a in inputs.items()],
                               [value(output, q.shape)], graph.constants)
            model = h.make_model(net, opset_imports=[h.make_opsetid("", 17)], ir_version=9)
            with patch.object(worker, "report"):
                run = worker.Inference(ort, lambda *, cpu: model.SerializeToString(), "cpu")
                np.testing.assert_allclose(run(inputs)[0], expected, atol=1e-6)

    def test_tiny_clips_and_partial_resampling_phases(self):
        for frames in (1, 2, 146, 147, 159, 160, 161, 48001):
            src = np.zeros((2, frames), np.float32)
            low = separate.resample(src, (frames * 147 + 159) // 160, 160, 147)
            high = separate.resample(low, frames, 147, 160)
            np.testing.assert_array_equal(high, src)
        features, _, _ = separate.prepare(np.zeros((2, 1), np.float32))
        self.assertEqual(features["freq"].shape, (1, 4, 2048, 336))
        self.assertEqual(features["time"].shape, (1, 2, 1, separate.LENGTH))
        self.assertTrue(np.isfinite(features["freq"]).all())

    def test_model_overlap_keeps_outer_samples(self):
        # Feed a constant prediction through the actual segment windows and
        # output resampler. The first and last frames each have just one vote.
        frames = 8 * separate.RATE + 1
        audio = np.zeros((2, frames), np.float32)

        def constant(outputs, head, fs, ts, count):
            return np.full((2, count), .25, np.float32)

        with patch.object(separate, "restore", constant):
            result = separate.separate_window(audio, lambda _: None, [({}, [0])], lambda _: None)
        length = (frames * 147 + 159) // 160
        expected = separate.resample(np.full((2, length), .25, np.float32), frames, 147, 160)
        np.testing.assert_allclose(result, expected, atol=1e-7)

    def test_overlap_and_short_tail_reconstruct_in_editor_time(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            original = np.zeros((separate.WINDOW + 1, 2), np.float32)
            original[separate.WINDOW - separate.OVERLAP:, 0] = .75
            original[-1, 1] = .25
            original.tofile(folder / "mix.f32")
            fractions = []
            lengths = []

            def mock(audio, progress):
                lengths.append(audio.shape[1])
                progress(.5)
                progress(1)
                return audio * (.25 if len(lengths) == 1 else .5)

            separate.process(folder, len(original), "vocals", mock, fractions.append)
            self.assertEqual(lengths, [separate.WINDOW, separate.OVERLAP + 1])
            self.assertEqual(fractions, sorted(fractions))
            self.assertEqual(fractions[-1], 1)
            first, second = (np.fromfile(folder / f"part-{i}.f32", "<f4").reshape(-1, 2) for i in range(2))
            np.testing.assert_allclose(first + second, original, atol=1e-7)
            self.assertAlmostEqual(first[-1, 1], .125)
            self.assertAlmostEqual(first[-1 - separate.OVERLAP // 2, 0], .75 * .375, places=5)

    def test_cached_model_is_checked_without_network(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(studio_models.urllib.request, "urlopen") as network:
            path = Path(tmp) / "weights"
            path.write_bytes(b"fixture")
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            self.assertEqual(worker.fetch(path.parent, path.name, "", digest, "test"), path)
            network.assert_not_called()

    def test_failed_gpu_retries_same_segment_on_cpu(self):
        class FakeSession:
            def __init__(self, providers):
                self.providers = providers

            def get_providers(self):
                return self.providers

            def disable_fallback(self):
                pass

            def run(self, _, inputs):
                if len(self.providers) > 1:
                    raise RuntimeError("device lost")
                return [inputs["time"]]

        with patch.object(worker, "report"), patch("onnxruntime.InferenceSession",
                side_effect=lambda _, options, providers: FakeSession(providers)), \
                patch("onnxruntime.get_available_providers", return_value=["DmlExecutionProvider", "CPUExecutionProvider"]):
            import onnxruntime as ort
            graphs = []

            def build_graph(*, cpu):
                graphs.append(cpu)
                return b""

            engine = worker.Inference(ort, build_graph, "directml")
            self.assertEqual(engine.backend, "DirectML")
            self.assertFalse(engine.options.enable_mem_pattern)
            self.assertTrue(engine.options.enable_mem_reuse)
            sample = np.zeros(4)
            self.assertIs(engine({"time": sample})[0], sample)
            self.assertIn("CPU", engine.backend)
            self.assertEqual(graphs, [False, True])
            self.assertFalse(engine.options.enable_mem_reuse)
            self.assertFalse(engine.options.enable_cpu_mem_arena)


if __name__ == "__main__":
    unittest.main()
