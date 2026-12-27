"""Local, single-job separation worker. Only model/runtime downloads use the network."""
import argparse
import os
from pathlib import Path
import shutil
import sys
import zipfile

os.environ["OPENBLAS_NUM_THREADS"] = "1"
os.environ["OMP_NUM_THREADS"] = "1"
import certifi
import numpy as np
from network import h, value
from separate import MODES, load, process, separate_window

from studio_models import fetch, model, report
import studio_audio

# CUDA is an optional, explicit download. Both preview installers target x86-64
# with CPython 3.12. Keep the wheel pinned to the bundled runtime ABI.
CUDA = {
    "win32": (
        "48/9e/f95af15627c8b9f866f2e372e467a9f1e14e7ebec224ed4b8e71ce970c81/"
        "onnxruntime_gpu-1.22.0-cp312-cp312-win_amd64.whl",
        "89cfd71e1ba17a4668e8770e344f22cde64bfd70b2ad3d03b8a390d4414b5995",
    ),
    "linux": (
        "b5/5c/3f9700ba277d52c121dd2cebc8a672fb60b53e888972fc6682b6692a766c/"
        "onnxruntime_gpu-1.22.0-cp312-cp312-manylinux_2_27_x86_64.manylinux_2_28_x86_64.whl",
        "86b064c8f6cbe6da03f51f46351237d985f8fd5eb907d3f9997ea91881131a13",
    ),
}
PROVIDERS = {"DmlExecutionProvider": "DirectML", "CUDAExecutionProvider": "CUDA",
             "CPUExecutionProvider": "CPU"}


def runtime(cache, device):
    if device == "cuda":
        name, digest = CUDA[sys.platform]
        wheel = fetch(cache, "cuda-1.22.0.whl", "https://files.pythonhosted.org/packages/" + name,
                      digest, "NVIDIA runtime")
        # Extract only runtime files into the private job. Never import an
        # unverified copy from a previous invocation.
        report("Preparing CUDA")
        with zipfile.ZipFile(wheel) as archive:
            for item in archive.namelist():
                if item.startswith("onnxruntime/capi/") or item == "onnxruntime/__init__.py":
                    archive.extract(item, "cuda")
        sys.path.insert(0, str(Path("cuda").resolve()))
    if hasattr(sys, "_MEIPASS"):
        sys.path.insert(1 if device == "cuda" else 0, str(Path(sys._MEIPASS) / "ort"))
    import onnxruntime as ort
    if device == "cuda":
        ort.preload_dlls()
    return ort


class Inference:
    def __init__(self, ort, build_graph, device):
        self.ort, self.build_graph = ort, build_graph
        self.options = ort.SessionOptions()
        self.options.intra_op_num_threads = min(4, max(1, (os.cpu_count() or 2) // 2))
        self.options.inter_op_num_threads = 1
        self.options.execution_mode = ort.ExecutionMode.ORT_SEQUENTIAL
        self.options.add_session_config_entry("session.intra_op.allow_spinning", "0")
        requested = {"cuda": "CUDAExecutionProvider", "directml": "DmlExecutionProvider", "cpu": None,
                     "auto": "DmlExecutionProvider" if sys.platform == "win32" else None}[device]
        self.fallback = bool(requested)
        if requested in ort.get_available_providers():
            if requested == "DmlExecutionProvider":
                self.options.enable_mem_pattern = False
            try:
                self.open([requested, "CPUExecutionProvider"])
                return
            except Exception:
                pass
        self.open(["CPUExecutionProvider"])

    def open(self, providers):
        cpu = providers[0] == "CPUExecutionProvider"
        if cpu:
            # Demucs' largest activations are short-lived. Keeping their
            # buffers reserved between layers and windows can exhaust RAM.
            self.options.enable_cpu_mem_arena = False
            self.options.enable_mem_pattern = False
            self.options.enable_mem_reuse = False
        graph = self.build_graph(cpu=cpu)
        self.session = self.ort.InferenceSession(graph, self.options, providers=providers)
        self.session.disable_fallback()
        self.backend = PROVIDERS[self.session.get_providers()[0]]
        if self.fallback and self.backend == "CPU":
            self.backend = "CPU (GPU unavailable)"
        report("Separating", backend=self.backend)

    def __call__(self, inputs):
        try:
            outputs = self.session.run(None, inputs)
            if not all(np.isfinite(x).all() for x in outputs):
                raise ValueError("Invalid samples from the processor.")
            return outputs
        except Exception:
            if self.backend.startswith("CPU"):
                raise
            self.session = None
            self.open(["CPUExecutionProvider"])
            return self.session.run(None, inputs)


def smoke_test():
    ort = runtime(None, "cpu")
    graph = h.make_graph([h.make_node("Identity", ["in"], ["out"])], "Check",
                         [value("in", [1])], [value("out", [1])])
    model = h.make_model(graph, opset_imports=[h.make_opsetid("", 17)], ir_version=9)
    session = ort.InferenceSession(model.SerializeToString(), providers=["CPUExecutionProvider"])
    result = session.run(None, {"in": np.ones(1, np.float32)})
    if result[0].item() != 1 or not Path(certifi.where()).exists():
        raise RuntimeError("Incomplete stem worker")
    if sys.platform == "win32" and "DmlExecutionProvider" not in ort.get_available_providers():
        raise RuntimeError("Missing DirectML runtime")
    if "FLAC" not in studio_audio.comfy_audio.sf.available_formats():
        raise RuntimeError("Missing audio tools codec")
    print("Studio stems ready", ort.get_available_providers())


def check_stem_space(mode, frames):
    # mix.f32 is already on disk. The result planes are always stereo,
    # including for a mono source and a single stem plus its backing.
    parts = max(2, len(MODES[mode][1]))
    missing = parts * frames * 8 + (16 << 20) - shutil.disk_usage(".").free
    if missing > 0:
        raise ValueError(f"Free at least {(missing + 999_999) // 1_000_000} MB more on the "
                         f"temporary drive to split this clip into {parts} stems.")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=MODES)
    parser.add_argument("device", choices=["cpu", "auto", "directml", "cuda"])
    parser.add_argument("frames", type=int)
    args = parser.parse_args()
    if args.frames < 1 or Path("mix.f32").stat().st_size != args.frames * 8:
        raise ValueError("The source audio is incomplete.")
    check_stem_space(args.mode, args.frames)
    cache = Path(os.environ["STUDIO_STEM_CACHE"])
    cache.mkdir(parents=True, exist_ok=True)
    key = {"htdemucs": "standard", "htdemucs_6s": "six", "htdemucs_ft": "fine"}[MODES[args.mode][0]]
    path = model(cache, key)
    if args.device == "auto" and sys.platform == "linux" and (cache / "cuda-1.22.0.whl").is_file():
        args.device = "cuda"
    ort = runtime(cache, args.device)
    # Model and optional runtime downloads may have used the same volume.
    check_stem_space(args.mode, args.frames)
    report("Loading Demucs")
    build_graph, passes = load(args.mode, path)
    inference = Inference(ort, build_graph, args.device)
    process(Path.cwd(), args.frames, args.mode,
            lambda audio, progress: separate_window(audio, inference, passes, progress),
            lambda fraction: report("Separating", fraction, inference.backend))


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        smoke_test()
    else:
        try:
            if sys.argv[1:] == ["--audio-tools"]:
                studio_audio.run(lambda: runtime(None, "cpu"))
            else:
                main()
        except Exception as error:
            Path("failure").write_text(str(error)[:450] or "Unable to split this clip.", encoding="utf-8")
            raise
