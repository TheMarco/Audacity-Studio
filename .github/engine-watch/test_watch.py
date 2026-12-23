import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import watch


class EngineWatchTests(unittest.TestCase):
    def setUp(self):
        repo = TemporaryDirectory()
        self.addCleanup(repo.cleanup)
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(repo.name)
        watch.git("init", "-q", "-b", "master")
        watch.git("config", "user.name", "Studio test")
        watch.git("config", "user.email", "studio@example.invalid")
        watch.git("config", "commit.gpgsign", "false")
        self.base = self.change("README.md", "Base")

    def change(self, path, subject):
        file = Path(path)
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(subject)
        watch.git("add", "-A")
        watch.git("commit", "-qm", subject)
        return watch.commit("HEAD")

    def test_merge_and_revert_are_both_visible(self):
        ui = self.change("src/appshell/menu.qml", "Menu only")
        self.assertEqual(watch.scan(self.base, ui, set()), (1, []))
        watch.git("checkout", "-qb", "audio")
        path = "au3/libraries/au3-mixer/Mix.cpp"
        self.change(path, "Mix levels")
        watch.git("checkout", "-q", "master")
        watch.git("merge", "-q", "--no-ff", "-m", "Land mixer changes", "audio")
        merged = watch.commit("HEAD")
        watch.git("revert", "--no-edit", "-m", "1", merged)
        head = watch.commit("HEAD")
        total, items = watch.scan(self.base, head, {path})
        self.assertEqual(total, 3)
        self.assertEqual([item[0] for item in items], [merged, head])
        self.assertEqual(items[0][2], {"Engine": [(path, True)]})
        self.assertEqual(watch.scan(head, head, set()), (0, []))

    def test_integration_fix_and_invalid_checkpoint(self):
        path = "src/au3wrap/internal/au3project.cpp"
        head = self.change(path, "Handle failed compaction")
        _, items = watch.scan(self.base, head, set())
        self.assertEqual(items[0][2], {"Integration": [(path, False)]})
        with self.assertRaises(SystemExit):
            watch.scan(head, self.base, set())

    def test_staged_assets_and_build_inputs(self):
        for path in ("src/shared/types/decibel.cpp", "share/nyquist-runtime/init.lsp",
                     "src/effects/builtin_collection/tonegen/toneeffect.cpp"):
            self.assertEqual(watch.category(path), "Engine")
        self.assertEqual(watch.category("muse_deps"), "Build")
        self.assertIsNone(watch.category("share/locale/audacity_fr.ts"))

    def test_studio_equivalents(self):
        for folder in ("importexport", "effects/effects_base", "trackedit", "record"):
            self.assertEqual(watch.category(f"src/{folder}/internal/service.cpp"), "Integration")
            self.assertIsNone(watch.category(f"src/{folder}/Dialog.qml"))

    def test_issue_preserves_unfinished_work_with_no_new_commits(self):
        rows = {self.base: ("Partial", "Finish the project load guards.")}
        body = watch.issue_body([], rows)
        self.assertIn("Finish the project load guards.", body)
        self.assertIn("New changes to review (0)", body)
        rows[self.base] = ("Ported", "Done.")
        item = (self.base, "@mention", {"Integration": []})
        body = watch.issue_body([item] * 1000, rows)
        self.assertNotIn("@mention", body)
        self.assertNotIn("Done.", body)
        self.assertIn("New changes to review (1000)", body)
        self.assertIn("complete list", body)
        self.assertLess(len(body), 65536)
