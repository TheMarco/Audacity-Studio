#!/usr/bin/env bash
# Seal the frozen Python worker from the innermost code out. PyInstaller
# can embed either libpython.dylib or a versioned Python.framework.
set -euo pipefail

helper="${1:?Pass the staged StudioAudioWorker.app}"
shift
frameworks="${helper}/Contents/Frameworks"
[[ -d "${frameworks}" && -x "${helper}/Contents/MacOS/StudioAudioWorker" ]]
flags=(--force --options runtime "$@")

# -depth signs each framework's actual binary and nested code before its
# resource seal. Skip symlinks, including Versions/Current and alias paths.
find "${frameworks}" -depth \( -type f -o \( -type d -name '*.framework' \) \) -print0 |
while IFS= read -r -d '' item; do
    if [[ -f "${item}" ]]; then
        kind="$(file -b "${item}")"
        [[ "${kind}" == *Mach-O* ]] || continue
    fi
    codesign "${flags[@]}" "${item}"
done

codesign "${flags[@]}" "${helper}"
codesign --verify --deep --strict "${helper}"
"${helper}/Contents/MacOS/StudioAudioWorker" --self-test
