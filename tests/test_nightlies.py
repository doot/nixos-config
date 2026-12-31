"""Exercise the nvd filter against disposable system generations."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

PROFILES = "<<< /nix/var/nix/profiles/system-1023-link\n>>> /nix/var/nix/profiles/system-1024-link\n"
CLOSURE = "Closure size: 3012 -> 3012 (31 paths added, 31 paths removed, delta +0, disk usage -8.0MiB)."
OLD = "20261218-121945-e832d45d"
NEW = "20261221-010340-d3ea91de"


class Nightlies(unittest.TestCase):
    """Compare the complete notification, including unmoved nvd rows."""

    command = (sys.executable, "modules/nixos-changelog/changelog.py")

    def _format(self, diff: str, old: dict[str, str] | None, new: dict[str, str], limit: int = sys.maxsize) -> str:
        with tempfile.TemporaryDirectory() as tmp:
            profiles = Path(tmp) / "old", Path(tmp) / "new"
            for profile, versions in zip(profiles, (old, new), strict=True):
                if versions is not None:
                    manifest = profile / "etc/nixos-changelog/nightlies.json"
                    manifest.parent.mkdir(parents=True)
                    manifest.write_text(json.dumps(versions))
            return subprocess.check_output([*self.command, *profiles, str(limit)], input=diff, text=True)

    def test_mixed_update(self) -> None:
        """Keep ordinary rows in source order above the grouped WezTerm changes."""
        regular = f"""{PROFILES}Version changes:
[U.]  #1  immich                   3.4.3 -> 4.0.0
[U*]  #2  immich-cli               3.4.3 -> 4.0.0
[U.]  #3  immich-ml                3.4.3 -> 4.0.0
[U.]  #4  python3.14-immich-model  0-unstable-2026-10-20 -> 0-unstable-2026-11-10
[U*]  #5  stylua                   2.6.0 -> 2.7.0
"""
        wezterm = f"""[U.]  #6  wezterm                  {OLD} -> {NEW}
[U*]  #7  wezterm-headless         {OLD} -> {NEW}
[U.]  #8  wezterm-terminfo         {OLD} -> {NEW}
"""
        added = "Added packages:\n[A+]  #1  ripgrep  15.1.0\n"
        grouped = f"Nightly updates:\nWezTerm: {OLD} -> {NEW}\n  [U.] #6 wezterm, [U*] #7 wezterm-headless, [U.] #8 wezterm-terminfo\n"
        self.assertEqual(self._format(regular + wezterm + added + CLOSURE, {"wezterm": OLD}, {"wezterm": NEW}), regular + added + grouped + CLOSURE)

    def test_same_version_counts(self) -> None:
        """Keep mixed versions and selection changes visible above count-only rows."""
        counts = """[C*]  #01  alejandra  5.0.0 -> 5.0.0 x2
[C.]  #02  bash       5.3p20 x2 -> 5.3p20 x3
[C*]  #03  fzf        0.76.0 x12, 0.76.0-man -> 0.76.0, 0.76.0-man
"""
        versions = """[C.]  #04  lz4        1.10.0-lib x2 -> 1.10.0-lib x2, 1.11.1-lib
[C*]  #05  glibc      2.44-57, 2.44-79 -> 2.44-79, 2.44-94
[C+]  #06  selected   1 -> 1 x2
"""
        nightly = f"[U*]  #07  wezterm    {OLD} -> {NEW}\n"
        added = "Added packages:\n[A+]  #1  glow  3.1.0\n"
        diff = PROFILES + "Version changes:\n" + counts + versions + nightly + added + CLOSURE
        grouped = f"Nightly updates:\nWezTerm: {OLD} -> {NEW}\n  [U*] #07 wezterm\n"
        expected = PROFILES + "Version changes:\n" + versions + added + grouped + "Same-version count changes: 3\n" + counts + CLOSURE
        self.assertEqual(self._format(diff, {"wezterm": OLD}, {"wezterm": NEW}), expected)
        self.assertEqual(self._format("Version changes:\n" + counts + CLOSURE, None, {}), "Same-version count changes: 3\n" + counts + CLOSURE)

    def test_oversized_count_changes(self) -> None:
        """A long list of duplicate builds must not crowd out upgrades or additions."""
        counts = [f"[C.] #{i} lib{i} 1 x2 -> 1" for i in range(1, 51)]
        update = "[U*] #51 example 1 -> 2"
        added = "[A+] #1 glow 3.1.0"
        diff = "\n".join([PROFILES + "Version changes:", *counts, update, "Added packages:", added, CLOSURE])
        full = self._format(diff, None, {})
        preview = self._format(diff, None, {}, 512)
        self.assertLess(len(preview.encode()), 512)
        self.assertIn("Version changes: 51 (50 count-only) | Added packages: 1 | Removed packages: 0", preview)
        self.assertIn(f"Version changes:\n{update}\nAdded packages:\n{added}", preview)
        self.assertIn(f"Same-version count changes: 50\n{counts[0]}\n", preview)
        self.assertNotIn(counts[-1], preview)
        lines = preview.removeprefix(PROFILES).splitlines()
        notice = next(line for line in lines if "bytes omitted;" in line)
        kept = PROFILES + "\n".join(line for line in lines[1:] if line != notice)
        self.assertEqual(int(notice.split()[1]), len(full.encode()) - len(kept.encode()))

    def test_only_nightly_versions(self) -> None:
        """Report both families without leaving an empty version heading."""
        diff = f"""{PROFILES}Version changes:
[D*]  #01  neovim            37e2ee4 -> 4fe31d8
[D.]  #02  neovim-unwrapped  37e2ee4 -> 4fe31d8
[D.]  #03  tree-sitter-c-neovim  37e2ee4 -> 4fe31d8
[U+]  #04  wezterm-headless  {OLD} -> {NEW}
{CLOSURE}
"""
        expected = f"""{PROFILES}Nightly updates:
Neovim: 37e2ee4 -> 4fe31d8
  [D*] #01 neovim, [D.] #02 neovim-unwrapped, [D.] #03 tree-sitter-c-neovim
WezTerm: {OLD} -> {NEW}
  [U+] #04 wezterm-headless
{CLOSURE}
"""
        self.assertEqual(self._format(diff, {"wezterm": OLD, "neovim": "37e2ee4"}, {"wezterm": NEW, "neovim": "4fe31d8"}), expected)

    def test_neovim_revisions_reported_as_add_remove_pairs(self) -> None:
        """Pair additions and removals when nvd leaves the revision in the package name."""
        for new, added in [("4fe31d8", "neovim-unwrapped  4fe31d8"), ("b309885", "neovim-unwrapped-b309885  <none>")]:
            with self.subTest(new=new):
                diff = f"""{PROFILES}Added packages:
[A+]  #1  {added}
Removed packages:
[R-]  #1  neovim-unwrapped-d7178fb  <none>
[R.]  #2  tree-sitter-vim-neovim-d7178fb  <none>
{CLOSURE}"""
                expected = f"""{PROFILES}Removed packages:
[R.]  #2  tree-sitter-vim-neovim-d7178fb  <none>
Nightly updates:
Neovim: d7178fb -> {new}
  [R-] #1 -> [A+] #1 neovim-unwrapped
{CLOSURE}"""
                self.assertEqual(self._format(diff, {"neovim": "d7178fb"}, {"neovim": new}), expected)

    def test_grammar_list_wraps_between_packages(self) -> None:
        """Wrap grammar names without splitting labels or repeating the version change."""
        names = [f"tree-sitter-{lang}-neovim" for lang in ("c", "diff", "lua", "markdown", "markdown_inline", "query", "vim", "vimdoc")]
        rows = [f"[D.]  #{i}  {name}  37e2ee4 -> 4fe31d8" for i, name in enumerate(names, 1)]
        diff = "\n".join(["Version changes:", *rows, CLOSURE])
        formatted = self._format(diff, {"neovim": "37e2ee4"}, {"neovim": "4fe31d8"})
        self.assertEqual(formatted.count("37e2ee4 -> 4fe31d8"), 1)
        for i, name in enumerate(names, 1):
            self.assertIn(f"[D.] #{i} {name}", formatted)
        self.assertLessEqual(max(map(len, formatted.splitlines())), 100)

    def test_oversized_nightlies_keep_each_transition(self) -> None:
        """Ordinary updates take priority over the optional grammar list."""
        old = {"neovim": "37e2ee4", "wezterm": OLD}
        new = {"neovim": "4fe31d8", "wezterm": NEW}
        rows = [f"[U.] #{i} tree-sitter-lang{i}-neovim 37e2ee4 -> 4fe31d8" for i in range(1, 41)]
        rows.append(f"[U*] #41 wezterm {OLD} -> {NEW}")
        limit = 1024
        for count in (0, 16):
            with self.subTest(ordinary=count):
                ordinary = [f"[U.] #{i} example{i} 1 -> 2" for i in range(42, 42 + count)]
                diff = "\n".join([PROFILES + "Version changes:", *ordinary, *rows, CLOSURE])
                full = self._format(diff, old, new)
                preview = self._format(diff, old, new, limit)
                self.assertGreaterEqual(len(full.encode()), limit)
                self.assertLess(len(preview.encode()), limit)
                self.assertIn("Neovim: 37e2ee4 -> 4fe31d8", preview)
                self.assertIn(f"WezTerm: {OLD} -> {NEW}", preview)
                self.assertTrue(preview.endswith(CLOSURE))
                self.assertIn(f"Version changes: {len(rows) + len(ordinary)} |", preview)
                for row in ordinary:
                    self.assertIn(row, preview)
                self.assertIn("tree-sitter-lang1-neovim", preview)
                self.assertNotIn("tree-sitter-lang40-neovim", preview)
                lines = preview.removeprefix(PROFILES).splitlines()
                notice = next(line for line in lines if "bytes omitted;" in line)
                kept = PROFILES + "\n".join(line for line in lines[1:] if line != notice)
                self.assertEqual(int(notice.split()[1]), len(full.encode()) - len(kept.encode()))

    def test_no_matching_nightlies(self) -> None:
        """Preserve stable versions, mixed versions and unrelated packages verbatim."""
        diff = f"""{PROFILES}Version changes:
[U*]  #1  neovim          0.11.5 -> 0.12.0
[U.]  #2  wezterm         20240203-110809-5046fc22 -> 20240203-110810-5046fc23
[U.]  #3  wezterm-helper  {OLD} -> {NEW}
[C*]  #4  wezterm-headless  1.0, {OLD} -> 1.0, {NEW}
[U.]  #5  unrelated       0-unstable-2026-10-20 -> 0-unstable-2026-11-10
[U.]  #6  wezterm-terminfo  0-unstable-2026-11-20 -> {NEW}
{CLOSURE}"""
        self.assertEqual(self._format(diff, {"wezterm": OLD, "neovim": "37e2ee4"}, {"wezterm": NEW, "neovim": "4fe31d8"}), diff)

    def test_unverified_transitions_stay_prominent(self) -> None:
        """Require matching manifests in both generations before grouping rows."""
        diff = PROFILES + f"Version changes:\n[U*]  #1  neovim  1234567 -> 3456789\n{CLOSURE}"
        for old, new in [
            (None, {"neovim": "3456789"}),
            ({}, {"neovim": "3456789"}),
            ({"neovim": "1234567"}, {}),
            ({"neovim": "1111111"}, {"neovim": "3456789"}),
        ]:
            with self.subTest(old=old, new=new):
                self.assertEqual(self._format(diff, old, new), diff)

    def test_incomplete_diff_is_not_truncated(self) -> None:
        """Keep the final row ungrouped when the closure summary is missing."""
        for row in (f"[U*]  #1  wezterm  {OLD} -> {NEW}", "[C.]  #1  example  1.0 x2 -> 1.0"):
            with self.subTest(row=row):
                diff = f"{PROFILES}Version changes:\n{row}"
                self.assertEqual(self._format(diff, {"wezterm": OLD}, {"wezterm": NEW}), diff)


if __name__ == "__main__":
    unittest.main()
