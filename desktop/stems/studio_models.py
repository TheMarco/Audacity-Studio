"""Catalog and atomic, verified installs shared by the three Studio editors."""
import errno
import hashlib
import json
import os
from pathlib import Path
import shutil
import ssl
import urllib.error
import urllib.request
from uuid import uuid4

import certifi

MODELS = {entry["id"]: entry for entry in json.loads(
    Path(__file__).with_name("models.json").read_text(encoding="utf-8"))}


def report(stage, fraction=0, backend=""):
    tmp = Path("progress.tmp")
    tmp.write_text(json.dumps(dict(stage=stage, fraction=fraction, backend=backend)), encoding="utf-8")
    tmp.replace("progress.json")


def verified(target, digest):
    if target.is_file():
        with target.open("rb") as file:
            return hashlib.file_digest(file, "sha256").hexdigest() == digest
    return False


def _check_space(cache, size, label):
    required = size + (8 << 20)
    if size and shutil.disk_usage(cache).free < required:
        raise ValueError(f"Free at least {(required + 999_999) // 1_000_000} MB for {label}.")


def fetch(cache, name, url, digest, label, size=None, progress=report):
    target = cache / name
    if verified(target, digest):
        return target
    if size:
        _check_space(cache, size, label)
    stage = "Downloading " + label
    progress(stage)
    # Keep staging and the atomic rename on the volume we checked. The host
    # supplies a private name so it can remove the file even after a hard stop.
    staging = os.getenv("STUDIO_MODEL_PARTIAL") or f".studio-{uuid4().hex}.partial"
    download = cache / Path(staging).name
    created = False
    check = hashlib.sha256()
    context = ssl.create_default_context()
    context.load_verify_locations(certifi.where())
    try:
        with urllib.request.urlopen(url, timeout=45, context=context) as src, download.open("xb") as dst:
            created = True
            total = size or int(src.headers.get("Content-Length", "0"))
            if not size and total:
                _check_space(cache, total, label)
            while block := src.read(1024 * 1024):
                check.update(block)
                dst.write(block)
                progress(stage, min(1, dst.tell() / total) if total else 0)
        if check.hexdigest() != digest:
            raise ValueError(f"The {label} download didn’t match the catalog. Try again or update Studio.")
        download.replace(target)
    except (TimeoutError, urllib.error.URLError) as exc:
        raise ValueError(f"Couldn’t download {label}. Check your connection and try again.") from exc
    except OSError as exc:
        if exc.errno == errno.ENOSPC:
            raise ValueError(f"Not enough space to download {label}. Free some disk space and try again.") from exc
        raise
    finally:
        if created:
            download.unlink(missing_ok=True)
    return target


def model(cache, key, action="install"):
    item = MODELS[key]
    target = cache / item["file"]
    if action == "remove":
        target.unlink(missing_ok=True)
        return None
    report("Checking " + item["engine"])
    if action == "verify":
        if not verified(target, item["sha256"]):
            raise ValueError(f"{item['engine']} needs a fresh download. Choose Repair.")
        return target
    cache.mkdir(parents=True, exist_ok=True)
    return fetch(cache, item["file"], item["url"], item["sha256"], item["engine"], item["bytes"])
