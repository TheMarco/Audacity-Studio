"""Fixed-shape Hybrid Transformer Demucs, matching StudioStemWorker/DemucsGraph.swift.

Use ONNX opset 17 throughout, including attention, so the same graph can run
on DirectML, CUDA and the CPU. Four fine-tuned passes share one session.
"""
import json
import numpy as np
from onnx import helper as h, numpy_helper, TensorProto

LENGTH = 343980
FINE = ("f7e0c4bc", "d12395a8", "92cfc3b6", "04573f0d")


def parameters(path, prefix, *, mapped=False):
    # Called only after the whole safetensors file matches its pinned digest.
    with path.open("rb") as file:
        header = json.loads(file.read(int.from_bytes(file.read(8), "little")))
        data = np.memmap(file, mode="r", offset=file.tell(), dtype=np.float16)
    for name, info in header.items():
        if name.startswith(prefix + "."):
            start, end = info["data_offsets"]
            weight = data[start // 2:end // 2].reshape(info["shape"])
            if weight.ndim == 3:
                weight = weight[:, :, None, :]
            yield name.split(".", 1)[1], weight if mapped else weight.astype(np.float32)


def value(name, shape):
    return h.make_tensor_value_info(name, TensorProto.FLOAT, shape)


class Graph:
    def __init__(self, weights, six, *, cpu=False):
        self.nodes = []
        self.constants = []
        self.weights = weights
        self.cpu = cpu
        self.width = 384 if six else 512
        self.sources = 6 if six else 4

    def constant(self, array):
        name = f"c{len(self.constants)}"
        self.constants.append(numpy_helper.from_array(np.asarray(array), name))
        return name

    def op(self, kind, *args, outputs=1, **attrs):
        inputs = [arg if isinstance(arg, str) else self.constant(np.float32(arg)) for arg in args]
        names = [f"v{len(self.nodes)}_{i}" for i in range(outputs)]
        self.nodes.append(h.make_node(kind, inputs, names, **attrs))
        return names[0] if outputs == 1 else names

    def reshape(self, x, *shape):
        return self.op("Reshape", x, self.constant(np.array(shape, np.int64)))

    def gelu(self, x):
        op = self.op
        return op("Mul", op("Mul", x, .5), op("Add", 1, op("Erf", op("Mul", x, 2 ** -.5))))

    def glu(self, x):
        left, right = self.op("Split", x, axis=1, outputs=2)
        return self.op("Mul", left, self.op("Sigmoid", right))

    def norm(self, x, key, axes=(2,)):
        op = self.op
        delta = op("Sub", x, op("ReduceMean", x, axes=axes))
        variance = op("ReduceMean", op("Mul", delta, delta), axes=axes)
        standardized = op("Div", delta, op("Sqrt", op("Add", variance, 1e-5)))
        weight, bias = key + ".weight", key + ".bias"
        if 3 in axes:
            weight = self.reshape(weight, 1, -1, 1, 1)
            bias = self.reshape(bias, 1, -1, 1, 1)
        return op("Add", op("Mul", standardized, weight), bias)

    def conv(self, x, key, dilation=1, length=0, reverse=False):
        weight = key + ".weight"
        height, width = self.weights[weight].shape[-2:]
        sx, sy = (4 if width == 8 else 1), (4 if height == 8 else 1)
        px = 2 if width == 8 else width // 2 * dilation
        py = 2 if height == 8 else height // 2
        return self.op("ConvTranspose" if reverse else "Conv", x, weight, key + ".bias",
                       kernel_shape=[height, width], strides=[sy, sx], dilations=[1, dilation],
                       pads=[py, px, py, px + (-length % sx)])

    def residual(self, x, key):
        # Normalize over time and channels independently in each frequency band.
        for i in range(2):
            layer = f"{key}.dconv.layers.{i}."
            y = self.gelu(self.norm(self.conv(x, layer + "0", i + 1), layer + "1", (1, 3)))
            z = self.glu(self.norm(self.conv(y, layer + "3"), layer + "4", (1, 3)))
            scale = self.reshape(layer + "6.scale", 1, -1, 1, 1)
            x = self.op("Add", x, self.op("Mul", z, scale))
        return x

    def encode(self, x, prefix):
        skips = []
        length = LENGTH if prefix else 336
        for i in range(4):
            key = f"{prefix}encoder.{i}"
            y = self.gelu(self.conv(x, key + ".conv", length=length))
            x = self.glu(self.conv(self.residual(y, key), key + ".rewrite"))
            if not prefix and i == 0:
                embedding = self.op("Transpose", "freq_emb.embedding.weight", perm=[1, 0])
                x = self.op("Add", x, self.op("Mul", self.reshape(embedding, 1, 48, 512, 1), 2))
            skips.append((x, length))
            if prefix:
                length = (length + 3) // 4
        return skips

    def decode(self, x, prefix, skips):
        for i, (skip, length) in enumerate(reversed(skips)):
            key = f"{prefix}decoder.{i}"
            x = self.glu(self.conv(self.op("Add", x, skip), key + ".rewrite"))
            x = self.conv(self.residual(x, key), key + ".conv_tr", length=length, reverse=True)
            if i < 3:
                x = self.gelu(x)
        return x

    def linear(self, x, weight, bias):
        return self.op("Add", self.op("MatMul", x, self.op("Transpose", weight, perm=[1, 0])), bias)

    def dense(self, x, key):
        return self.linear(x, key + ".weight", key + ".bias")

    def scaled_attention(self, q, k, v):
        op = self.op
        keys = op("Transpose", k, perm=[0, 1, 3, 2])
        scale = (self.width // 8) ** -.5

        def attend(rows):
            scores = op("MatMul", op("Mul", rows, scale), keys)
            return op("MatMul", op("Softmax", scores, axis=-1), v)

        if not self.cpu:
            return attend(q)
        # A full 8 x 2688 x 2688 score tensor alone takes 220 MiB.
        # Each query row still attends to every key. Only the independent
        # rows are batched, for both 2688 and 1344 position inputs.
        blocks = op("Split", q, axis=2, outputs=4)
        return op("Concat", *(attend(block) for block in blocks), axis=2)

    def attention(self, x, context, key):
        op = self.op
        size = self.width // 8
        query = self.norm(x, key + ".norm1")
        other = query if context is None else self.norm(context, key + ".norm2")
        name = key + (".self_attn." if context is None else ".cross_attn.")
        weights = op("Split", name + "in_proj_weight", axis=0, outputs=3)
        biases = op("Split", name + "in_proj_bias", axis=0, outputs=3)

        def project(data, i):
            projection = self.linear(data, weights[i], biases[i])
            return op("Transpose", self.reshape(projection, 1, -1, 8, size), perm=[0, 2, 1, 3])

        q, k, v = project(query, 0), project(other, 1), project(other, 2)
        attended = self.scaled_attention(q, k, v)
        flat = self.reshape(op("Transpose", attended, perm=[0, 2, 1, 3]), 1, -1, self.width)
        x = op("Add", x, op("Mul", self.dense(flat, name + "out_proj"), key + ".gamma_1.scale"))
        y = self.norm(x, key + (".norm2" if context is None else ".norm3"))
        y = self.dense(self.gelu(self.dense(y, key + ".linear1")), key + ".linear2")
        return self.norm(op("Add", x, op("Mul", y, key + ".gamma_2.scale")), key + ".norm_out", (1, 2))

    def positions(self, spectral):
        half = self.width // 2
        if spectral:
            row = np.arange(2688)[:, None]
            scale = 10000 ** (-np.arange(half // 2) / (half // 2))
            angles = np.concatenate([(row // 8) * scale, (row % 8) * scale], axis=1)
            result = np.stack((np.sin(angles), np.cos(angles)), -1).reshape(2688, self.width)
        else:
            angles = np.arange(1344)[:, None] / 10000 ** (np.arange(half) / (half - 1))
            result = np.concatenate((np.cos(angles), np.sin(angles)), axis=1)
        return self.constant(result.astype(np.float32))

    def build(self):
        def project(x, name):
            return x if self.sources == 6 else self.conv(x, "channel_" + name)

        def tokens(skips, suffix):
            x = project(skips[-1][0], "upsampler" + suffix)
            x = self.reshape(self.op("Transpose", x, perm=[0, 3, 2, 1]), 1, -1, self.width)
            return self.op("Add", self.norm(x, "crosstransformer.norm_in" + suffix), self.positions(not suffix))

        fs, ts = self.encode("freq", ""), self.encode("time", "t")
        f, t = tokens(fs, ""), tokens(ts, "_t")
        for i in range(5):
            old = f
            f = self.attention(f, t if i % 2 else None, f"crosstransformer.layers.{i}")
            t = self.attention(t, old if i % 2 else None, f"crosstransformer.layers_t.{i}")

        def output(x, shape, suffix, prefix, skips):
            x = self.op("Transpose", self.reshape(x, *shape), perm=[0, 3, 2, 1])
            return self.decode(project(x, "downsampler" + suffix), prefix, skips)

        f = output(f, (1, 336, 8, self.width), "", "", fs)
        t = output(t, (1, 1344, 1, self.width), "_t", "t", ts)
        inputs = [value("freq", [1, 4, 2048, 336]), value("time", [1, 2, 1, LENGTH])]
        inputs.extend(value(key, array.shape) for key, array in self.weights.items())
        outputs = [value(f, [1, self.sources * 4, 2048, 336]), value(t, [1, self.sources * 2, 1, LENGTH])]
        graph = h.make_graph(self.nodes, "StudioDemucs", inputs, outputs, self.constants)
        return h.make_model(graph, opset_imports=[h.make_opsetid("", 17)], ir_version=9).SerializeToString()
