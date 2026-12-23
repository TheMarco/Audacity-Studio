# Reviewing Audacity engine updates

The [workflow](../workflows/studio-engine-watch.yml) runs daily at 07:23 UTC, on manual dispatch and when its own files change on main. A run with candidates produces a warning, a job summary and an `audacity-engine-review` artifact. Findings stay in each report until someone updates [reviewed.txt](reviewed.txt). The check never applies a patch, publishes a build or advances the checkpoint.

## Read the report

The comparison follows the first parents of Audacity master. For each merge, it looks at the result relative to the previous master commit. This includes conflict resolutions, gives each merged pull request one entry and keeps subsequent reverts visible. A moved file is checked under both its old and new paths.

| Group | What to check |
| --- | --- |
| Engine | Check the audio libraries, codecs, effects and Nyquist assets against [Studio’s build](../../swiftui/engine/CMakeLists.txt). Some upstream modules are intentionally disabled. |
| Integration | Compare the upstream caller with [Studio’s bridge](../../swiftui/engine/src/). For example, compare transport handling even when Studio never compiles the Qt caller. |
| Build | Follow the dependency comparisons and look for fixes inside a submodule update. Check the pinned SDK and affected platforms before updating it. |

**Local** means the committed Studio file differs from Audacity 4.0.2. It flags a possible overlap. Review the actual hunks before deciding whether the patch conflicts. Keep the [path rules](watch.py) in sync with changes to CMake, packaged resources and upstream folder moves. A clean report only covers the watched paths.

## Reproduce a review

Run from the Studio repository root with the upstream remote pointing to `https://github.com/audacity/audacity.git` and the Audacity 4.0.2 tag available locally.

```sh
git fetch --no-tags --no-recurse-submodules --filter=blob:none upstream refs/heads/master:refs/remotes/upstream/master
python3 .github/engine-watch/watch.py
python3 -B -m unittest discover -s .github/engine-watch
```

For a historical example, this comparison should find the panned mono export fix and mark `Mix.cpp` as locally changed.

```sh
python3 .github/engine-watch/watch.py --since 3dd999520 --until 55bd44d57
```

## Bring over a fix

1. Inspect the linked upstream change and its prerequisites. For a merge, compare its first parent to the result with `git diff "$sha^1" "$sha" -- path/to/file`. Compare local changes with `git diff Audacity-4.0.2 HEAD -- path/to/file`.
2. Reproduce the relevant behavior in a focused Studio test. Use a separate branch or worktree. Apply just the required changes. Keep editor policy in the bridge where possible. If the behavior is already covered, record the evidence.
3. Run the affected [engine test](../../swiftui/engine/tests/) and check the result. For example, a file I/O change needs the project test. For worker changes also check the affected Windows and Linux builds in [Studio native engine](../workflows/studio-engine.yml).
4. Link the upstream and Studio commits, review decisions and checks in [engine updates](../../docs/engine-updates.md). Record deferred work explicitly. Advance `reviewed.txt` to the full **upstream** SHA at the end of the reviewed range in the same change. Use the report’s SHA even if master moved while reviewing. Never use Studio’s HEAD here.

If the checkpoint cannot be found on the first-parent chain, the workflow fails instead of reporting an empty list. Inspect upstream history in a full checkout. The scheduled job fetches at most 4,096 commits of depth. Review older ranges locally if needed.
