"""Offline tests for the portable worker. No network access or model required."""
import hashlib
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "stems"))
import separate
import worker
import studio_models


class WorkerTests(unittest.TestCase):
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
            engine = worker.Inference(ort, b"", "directml")
            self.assertEqual(engine.backend, "DirectML")
            self.assertFalse(engine.options.enable_mem_pattern)
            sample = np.zeros(4)
            self.assertIs(engine({"time": sample})[0], sample)
            self.assertIn("CPU", engine.backend)


if __name__ == "__main__":
    unittest.main()
