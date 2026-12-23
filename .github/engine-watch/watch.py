"""List changes that landed on Audacity master since Studio's last review."""

import argparse
from html import escape
import os
from pathlib import Path
import re
import subprocess


UPSTREAM = "https://github.com/audacity/audacity"
BASE = "7472497768314bcd4c641ef6dc91e366d92b2fcc"  # Audacity-4.0.2
REVIEWED = Path(__file__).with_name("reviewed.txt")
DEPENDENCIES = {"muse": "musescore/muse_framework", "muse_deps": "musescore/muse_deps"}


def git(*args):
    return subprocess.check_output(["git", *args]).decode("utf-8", errors="replace")


def commit(ref):
    return git("rev-parse", "--verify", "--end-of-options", ref + "^{commit}").strip()


def fetch(checkpoint):
    # Run in Actions' disposable checkout. Only history and trees are needed.
    options = ["fetch", "--quiet", "--no-recurse-submodules", "--no-tags", "--filter=blob:none"]
    git(*options, "--depth=1", UPSTREAM + ".git", BASE)
    for depth in (64, 256, 1024, 4096):
        git(*options, f"--depth={depth}", UPSTREAM + ".git", "refs/heads/master")
        head = commit("FETCH_HEAD")
        if checkpoint in git("rev-list", "--first-parent", head).splitlines():
            return head
    raise SystemExit("Review checkpoint missing from master. Check upstream history before changing reviewed.txt.")


def category(path):
    # Keep this aligned with swiftui/engine/CMakeLists.txt and staged resources.
    if path.endswith((".qml", ".qrc", ".ts")):
        return None
    if path.startswith(("au3/", "src/effects/builtin_collection/", "src/effects/nyquist/",
                        "src/au3audio/internal/defaultplaybackpolicy.", "src/shared/types/decibel.",
                        "share/nyquist-runtime/", "share/nyquist-plug-ins/")):
        return "Engine"
    if path in DEPENDENCIES or path == "src/au3wrap/au3wrapDefs.cmake" or path.startswith(
            ("buildscripts/cmake/", "src/au3wrap/thirdparty/")):
        return "Build"
    # Studio replaces these callers. Their fixes may require a bridge equivalent.
    if path.startswith(("src/au3wrap/", "src/au3audio/", "src/projectrecovery/",
                        "src/project/internal/", "src/project/tests/")):
        return "Integration"
    return None


def paths(before, after):
    # Both sides of a rename matter, including moves out of the engine.
    data = git("diff", "--no-renames", "--ignore-submodules=none", "--name-only", "-z", before, after)
    return data.split("\0")[:-1]


def dependency_link(sha, name):
    # A submodule bump can contain an audio fix with no hint in the parent PR.
    if name not in DEPENDENCIES:
        return ""
    pins = []
    for rev in (sha + "^1", sha):
        fields = git("ls-tree", rev, "--", name).split()
        if len(fields) < 3 or fields[1] != "commit":
            return ""
        pins.append(fields[2])
    url = f"https://github.com/{DEPENDENCIES[name]}/compare/{pins[0]}...{pins[1]}"
    return f" [Compare dependency revisions]({url})"


def scan(since, head, local):
    # Inspect every landing against its first parent, including merge resolutions.
    # A final tree diff alone would miss a change followed by a revert.
    # Read subjects from the log. Even 'git show -s' can fetch merge blobs.
    log = git("log", "--first-parent", "--reverse", "--format=%H%x09%s", "-z", f"{since}..{head}")
    revisions = [row.split("\t", 1) for row in log.split("\0") if row]
    if since != head and (not revisions or commit(revisions[0][0] + "^1") != since):
        raise SystemExit("The checkpoint must be on the first-parent history of the requested Audacity revision.")
    result = []
    previous = since
    for sha, subject in revisions:
        groups = {}
        for name in paths(previous, sha):
            kind = category(name)
            if kind:
                groups.setdefault(kind, []).append((name, name in local))
        if groups:
            result.append((sha, subject, groups))
        previous = sha
    return len(revisions), result


def report(since, head, studio, total, items):
    if since == head:
        status = f"**No new commits** · Audacity master is still at the reviewed [`{head[:9]}`]({UPSTREAM}/commit/{head})."
    else:
        status = (f"**{len(items)} to review** · {total} first-parent commits checked on master. "
                  f"[Compare {since[:9]}…{head[:9]}]({UPSTREAM}/compare/{since}...{head})")
    lines = [
        "# Audacity engine review",
        "",
        status,
        "",
        f"Studio `{studio[:9]}` · [Review guide](https://github.com/TheMarco/Audacity-Studio/blob/{studio}/.github/engine-watch/README.md)",
        "",
    ]
    if not items:
        return "\n".join(lines) + "\nNo changes in watched paths since the last review.\n"
    lines.extend([
        "**Local** marks paths changed in Studio since Audacity 4.0.2.",
        "Check engine changes for backports, integration changes for equivalent bridge behavior "
        "and build changes for dependency impact.",
        "",
    ])
    for sha, subject, groups in items:
        lines.extend([f"### [{sha[:9]}]({UPSTREAM}/commit/{sha}) <code>{escape(subject)}</code>", ""])
        for kind, files in groups.items():
            lines.append(f"**{kind}**")
            lines.append("")
            for name, changed in files:
                mark = " **Local**" if changed else ""
                lines.append(f"- <code>{escape(name)}</code>{mark}{dependency_link(sha, name)}")
            lines.append("")
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--since", help="Override the reviewed upstream commit for a local comparison")
    parser.add_argument("--until", default="upstream/master", help="Local upstream ref or commit")
    parser.add_argument("--fetch", action="store_true", help="Fetch shallow history in a disposable CI checkout")
    args = parser.parse_args()
    checkpoint = REVIEWED.read_text().strip()
    if not re.fullmatch("[a-f0-9]{40}", checkpoint):
        parser.error("reviewed.txt must contain a full upstream commit SHA")
    if args.fetch and (args.since or args.until != "upstream/master"):
        parser.error("Use local refs for custom comparisons")
    head = fetch(checkpoint) if args.fetch else commit(args.until)
    since = commit(args.since or checkpoint)
    studio = commit("HEAD")
    total, items = scan(since, head, set(paths(BASE, studio)))
    body = report(since, head, studio, total, items)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if not summary:
        print(body, end="")
        return
    Path("engine-review.md").write_text(body, encoding="utf-8")
    if len(body.encode()) > 900_000:
        body = body.split("### ", 1)[0] + "Download the artifact for the full list.\n"
    with open(summary, "a", encoding="utf-8") as out:
        out.write(body)
    if items:
        print(f"::warning title=Audacity engine review::{len(items)} upstream changes need review. See the job summary.")


if __name__ == "__main__":
    main()
