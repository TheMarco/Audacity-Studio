"""Explicit local ComfyUI round-trip for a user-chosen API workflow."""
from http.client import HTTPConnection
from io import BytesIO
import json
from struct import pack
import time
from urllib.parse import urlencode
from uuid import uuid4

import numpy as np
import soundfile as sf

from signal_tools import resample


def _part_name(node, index, used):
    meta = node.get("_meta")
    title = meta.get("title") if isinstance(meta, dict) else None
    candidates = (title, node["inputs"].get("filename_prefix"))
    for value in candidates:
        if not isinstance(value, str):
            continue
        base = value.replace("\\", "/").rstrip("/").split("/")[-1]
        base = " ".join("".join(c for c in base if c.isprintable()).split())[:64]
        if base and base.lower().replace(" ", "") not in {
            "saveaudio", "saveaudioadvanced", "saveaudio(advanced)", "comfyui", "audio"
        } and "%" not in base:
            break
    else:
        base = f"Part {index}"
    name = base
    n = 2
    while name.casefold() in used:
        name = f"{base} {n}"
        n += 1
    used.add(name.casefold())
    return name


def prepare(document, filename, prefix):
    try:
        workflow = json.loads(document)
    except (TypeError, ValueError) as exc:
        raise ValueError("Choose a ComfyUI workflow exported in API format (.json).") from exc
    if isinstance(workflow, dict):
        workflow = workflow.get("prompt", workflow)
    if not isinstance(workflow, dict) or not workflow or not all(
        isinstance(node, dict) and isinstance(node.get("inputs"), dict)
        and isinstance(node.get("class_type"), str) for node in workflow.values()
    ):
        raise ValueError("Use Export (API) in ComfyUI, then choose that JSON file.")
    sources = [key for key, node in workflow.items() if node["class_type"] == "LoadAudio"]
    sinks = [key for key, node in workflow.items() if node["class_type"] in ("SaveAudio", "SaveAudioAdvanced")]
    if len(sources) != 1 or not 1 <= len(sinks) <= 12:
        raise ValueError("Use one Load Audio and 1–12 Save Audio nodes with FLAC output.")
    outputs = []
    used = set()
    for i, key in enumerate(sinks, 1):
        sink = workflow[key]
        if sink["class_type"] == "SaveAudioAdvanced" and sink["inputs"].get("format") != "flac":
            raise ValueError("Choose FLAC in Save Audio (Advanced) and export the API workflow again.")
        if not _connected(workflow, sources[0], sink):
            raise ValueError("Connect Load Audio through the effect to every Save Audio node, then export again.")
        name = _part_name(sink, i, used)
        output_prefix = prefix if len(sinks) == 1 else f"{prefix}-{i:02d}"
        sink["inputs"]["filename_prefix"] = output_prefix
        outputs.append((key, output_prefix, name))
    workflow[sources[0]]["inputs"]["audio"] = filename
    return workflow, outputs


def _connected(workflow, source, sink):
    # A workflow can contain a disconnected Load Audio beside an unrelated
    # output. Check the graph before uploading or queueing the selection.
    links = [sink["inputs"].get("audio")]
    visited = set()
    while links:
        link = links.pop()
        if not (isinstance(link, list) and len(link) == 2 and isinstance(link[0], str)
                and type(link[1]) is int and link[0] in workflow and link[0] not in visited):
            continue
        visited.add(link[0])
        if link[0] == source:
            return True
        links.extend(workflow[link[0]]["inputs"].values())
    return False


def _upload(audio, rate, filename, boundary):
    """Stream IEEE float WAV from the mapped input in either storage layout."""
    channels, frames = audio.shape
    stride = 4 * channels
    size = frames * stride
    # WAVE_FORMAT_IEEE_FLOAT, with an empty extension and a frame-count fact
    # chunk. All lengths are known, so the multipart request needs no seeking.
    fmt = pack("<HHIIHHH", 3, channels, rate, rate * stride, stride, 32, 0)
    wave = (b"WAVEfmt " + pack("<I", len(fmt)) + fmt +
            b"fact" + pack("<II", 4, frames) + b"data" + pack("<I", size))
    header = (f'--{boundary}\r\nContent-Disposition: form-data; name="image"; filename="{filename}"'
              f'\r\nContent-Type: audio/wav\r\n\r\n').encode()
    header += b"RIFF" + pack("<I", len(wave) + size) + wave
    tail = f"\r\n--{boundary}--\r\n".encode()

    def blocks():
        yield header
        for start in range(0, frames, 32768):
            block = np.ascontiguousarray(audio[:, start:start+32768].T, dtype="<f4")
            yield memoryview(block).cast("B")
        yield tail

    return blocks(), len(header) + size + len(tail)


def request(port, method, route, data=None, mime="application/json", limit=8 << 20, *, length=None):
    connection = HTTPConnection("127.0.0.1", port, timeout=40)
    try:
        headers = {"Content-Type": mime}
        if length is not None:
            headers["Content-Length"] = str(length)
        connection.request(method, "/api" + route, data, headers)
        response = connection.getresponse()
        if response.status != 200:
            if response.status == 413:
                raise ValueError("This WAV exceeds ComfyUI’s upload limit. Select a shorter passage or raise the server’s upload limit.")
            if response.status == 404:
                raise ValueError("This ComfyUI route is unavailable. Check the port and update ComfyUI.")
            raise ValueError(f"ComfyUI returned {response.status}. Check the workflow and its installed nodes.")
        result = response.read(limit + 1)
        if len(result) > limit:
            raise ValueError("The ComfyUI response is too large for this selection.")
        return result
    except (OSError, TimeoutError) as exc:
        raise ValueError(f"Cannot reach ComfyUI on this computer at port {port}. Check that it’s running.") from exc
    finally:
        connection.close()


def process(audio, rate, document, port, report, tracks=None):
    if not isinstance(port, int) or not 1 <= port <= 65535:
        raise ValueError("Enter the local ComfyUI port, usually 8188.")
    if audio.shape[1] > min(600*rate, 48000*600):
        raise ValueError("Select a shorter region. ComfyUI accepts up to 10 minutes at 48 kHz.")
    prefix = "Studio-" + uuid4().hex
    filename = prefix + ".wav"
    workflow, outputs = prepare(document, filename, prefix)
    if len(outputs) != (len(tracks) if tracks is not None else 1):
        raise ValueError("The number of outputs changed. Choose the workflow again.")
    report("Sending selection to local ComfyUI")
    boundary = uuid4().hex
    body, length = _upload(audio, rate, filename, boundary)
    uploaded = json.loads(request(port, "POST", "/upload/image", body,
                                  "multipart/form-data; boundary=" + boundary, length=length))
    if uploaded.get("name") != filename:
        raise ValueError("ComfyUI didn’t accept the audio file.")
    queued = json.loads(request(port, "POST", "/prompt", json.dumps({"prompt": workflow}).encode()))
    job = queued.get("prompt_id")
    if not isinstance(job, str) or not job or "/" in job:
        raise ValueError("ComfyUI did not queue the workflow.")
    began = time.monotonic()
    while time.monotonic()-began < 3600:
        elapsed = int(time.monotonic()-began)
        report(f"Waiting for ComfyUI · {elapsed // 60}:{elapsed % 60:02d}")
        record = json.loads(request(port, "GET", "/history/" + job)).get(job)
        if record:
            if record.get("status", {}).get("status_str") == "error":
                raise ValueError("The workflow failed. Inspect the node error in ComfyUI.")
            files = []
            for node, key, name in outputs:
                saved = record.get("outputs", {}).get(node, {}).get("audio", [])
                if len(saved) != 1 or not saved[0].get("filename", "").startswith(key):
                    raise ValueError(f"Expected one output for {name}. Check the Save Audio nodes in ComfyUI.")
                files.append(saved[0])
            break
        time.sleep(.7)
    else:
        raise ValueError("ComfyUI didn’t finish within an hour. Check its queue.")
    if tracks is None:
        report("Reading ComfyUI output")
        result = _read(port, files[0], rate, audio.shape[1])
        if len(audio) == 1 and len(result) == 2:
            return result.mean(axis=0, keepdims=True)
        if len(audio) == 2 and len(result) == 1:
            return np.repeat(result, 2, axis=0)
        return result
    # Decode one output at a time into the job's mapped scratch files.
    # Nothing reaches the project until every file has passed validation.
    names, channels = [], []
    for i, (entry, (_, _, name)) in enumerate(zip(files, outputs)):
        report(f"Reading {name} · {i+1} of {len(files)}", i/len(files))
        result = _read(port, entry, rate, audio.shape[1])
        tracks[i][:] = result  # broadcast mono into both transport planes
        channels.append(len(result))
        names.append(name)
        del result
    return {"stemNames": names, "stemChannels": channels}


def _read(port, entry, rate, frames):
    query = urlencode({"filename": entry["filename"], "subfolder": entry.get("subfolder", ""), "type": "output"})
    data = request(port, "GET", "/view?" + query, limit=frames*24 + (2 << 20))
    with sf.SoundFile(BytesIO(data)) as src:
        out_rate = src.samplerate
        if (not 8000 <= out_rate <= 192000 or src.channels not in (1, 2)
                or abs(len(src)/out_rate - frames/rate) > .002 or not len(src)):
            raise ValueError("The workflow changed the duration or channel layout. Use a same-length audio effect.")
        result = src.read(dtype="float32", always_2d=True).T
        if result.shape[1] != len(src):
            raise ValueError("ComfyUI returned incomplete audio. Check the output file and try again.")
    del data
    result = resample(result, out_rate, rate)
    if result.shape[1] < frames:
        result = np.pad(result, ((0, 0), (0, frames - result.shape[1])), mode="edge")
    return result[:, :frames]
