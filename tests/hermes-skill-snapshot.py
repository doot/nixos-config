"""Exercise the patched snapshot module without loading the Hermes gateway."""

import errno
import json
import os
import shutil
import stat
import sys
import tempfile
import unittest
from contextlib import nullcontext
from contextvars import ContextVar
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

module = Path(sys.argv.pop(1)).resolve(strict=True)
sys.path.append(os.environ["src"])
import tools

# Load the patched modules first, without pulling in gateway and catalog dependencies.
tools.__path__.insert(0, str(module.parent))
from tools import skill_snapshot

catalog = SimpleNamespace(MARKER=".marker", lock_path=lambda: None, refuse=lambda *args, **kwargs: None)
with patch.dict(
    sys.modules,
    {
        "hermes_cli.skill_catalog": SimpleNamespace(provenance=catalog),
        "tools.skill_usage": SimpleNamespace(skill_file_lock=lambda path: nullcontext()),
        "utils": SimpleNamespace(atomic_write_bytes=None),
    },
):
    from tools import skill_manager_batch as batch

if not module.samefile(batch.__file__) or not module.with_name("skill_snapshot.py").samefile(skill_snapshot.__file__):
    raise RuntimeError("Expected the patched batch and snapshot modules")


class SkillSnapshots(unittest.TestCase):
    """Check permission decisions and failed restores in disposable trees."""

    def setUp(self) -> None:
        """Keep the live and scratch parents distinct for ACL selection."""
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.skill = root / "live" / "skill"
        self.scratch = root / "scratch"
        self.skill.mkdir(mode=0o700, parents=True)
        self.scratch.mkdir()

    def _inherit_setgid(self, *, plain_parent: Path | None = None) -> Mock:
        # Nix builders can prohibit setgid and lack extended attribute support.
        lstat = Path.lstat

        def inherited(path: Path) -> SimpleNamespace:
            info = lstat(path)
            mode = info.st_mode & ~stat.S_ISGID if path == plain_parent else info.st_mode | stat.S_ISGID
            return SimpleNamespace(st_mode=mode, st_uid=info.st_uid, st_gid=info.st_gid, st_mtime_ns=info.st_mtime_ns)

        self.enterContext(patch.object(Path, "lstat", inherited))
        return self.enterContext(patch.object(os, "listxattr", return_value=[]))

    def test_eperm_requires_matching_metadata(self) -> None:
        """A denied chmod is harmless only if the inherited mode already matches."""
        self._inherit_setgid()
        denied = PermissionError(errno.EPERM, "setgid chmod denied")
        with patch.object(os, "chmod", side_effect=denied) as chmod:
            skill_snapshot.copytree(self.skill, self.scratch / "match", symlinks=True)
            chmod.assert_called_once()

        self.skill.chmod(0o500)
        with patch.object(os, "chmod", side_effect=denied), self.assertRaises(PermissionError) as error:
            skill_snapshot.copytree(self.skill, self.scratch / "mismatch", symlinks=True)
        self.assertIs(error.exception, denied)

    def test_restore_from_plain_scratch_parent(self) -> None:
        """Staging inherits the live group's setgid bit regardless of the snapshot parent."""
        self._inherit_setgid(plain_parent=self.scratch)
        snap = self.scratch / "snapshot"
        snap.mkdir(mode=0o700)
        staged = self.skill.parent / "staged"
        with patch.object(os, "chmod", side_effect=PermissionError(errno.EPERM, "setgid chmod denied")) as chmod:
            skill_snapshot.copytree(snap, staged, symlinks=True)
            chmod.assert_called_once()
        self.assertEqual(staged.lstat().st_mode, snap.lstat().st_mode)

    def test_plain_scratch_preserves_ownership_checks(self) -> None:
        """An unrestricted CLI must not snapshot a file it cannot restore with the same owner."""
        child = self.skill / "SKILL.md"
        child.write_text("original")
        self._inherit_setgid(plain_parent=self.scratch)
        lstat = Path.lstat

        def foreign_owner(path: Path) -> SimpleNamespace:
            info = lstat(path)
            if path == child:
                info.st_uid += 1
            return info

        with patch.object(Path, "lstat", foreign_owner), self.assertRaisesRegex(OSError, "Cannot preserve owner and group"):
            skill_snapshot.copytree(self.skill, self.scratch / "snapshot", symlinks=True)

    def test_default_acl_on_either_parent(self) -> None:
        """Different inheritance rules require the standard copier."""
        listxattr = self._inherit_setgid()
        snap = self.scratch / "skill"
        snap.mkdir()
        for restoring, src, dst in ((False, self.skill, self.scratch / "copy"), (True, snap, self.skill.parent / "restored")):
            for parent in (src.parent, dst.parent):
                with self.subTest(restoring=restoring, parent=parent), patch.object(shutil, "copytree") as copy:
                    listxattr.side_effect = lambda path, acl=parent, **kw: ["system.posix_acl_default"] if path == acl else []
                    skill_snapshot.copytree(src, dst, symlinks=True)
                    copy.assert_called_once_with(src, dst, symlinks=True)

    def _fail_second_op(self) -> dict:
        def apply(op, **kwargs):
            if op["action"] == "patch":
                (self.skill / "SKILL.md").write_text("edited")
                return json.dumps({"success": True})
            return json.dumps({"success": False, "error": "missing file"})

        manager = SimpleNamespace(
            _skill_gate_bypass=ContextVar("bypass", default=True),
            _skill_mutation_locks=lambda names: nullcontext(),
            _find_skill=lambda name: {"path": self.skill},
            _skill_manage_from=apply,
            _validate_category=None,
        )
        ops = [
            {"action": "patch", "name": "skill", "content": "edited"},
            {"action": "remove_file", "name": "skill", "file_path": "references/missing"},
        ]
        with (
            patch.dict(sys.modules, {"tools.skill_manager_tool": manager, "tools.registry": SimpleNamespace(tool_error=None)}),
            patch("tools.skill_manager_guards._background_review_preflight", return_value=None),
            patch.object(tempfile, "tempdir", str(self.scratch)),
        ):
            result = json.loads(batch._skill_manage_batch(ops))
        self.assertEqual(result["failed_index"], 1)
        self.assertEqual(result["completed_before_failure"], 1)
        self.assertEqual(list(self.skill.parent.iterdir()), [self.skill])
        return result

    def test_batch_rollback(self) -> None:
        """Both copies must tolerate redundant setgid chmod without losing the original skill."""
        self._inherit_setgid()
        (self.skill / "SKILL.md").write_text("original")
        chmod = os.chmod
        denied = []

        def restrict(path, mode, **kwargs):
            if Path(path).is_dir():
                denied.append(path)
                raise PermissionError(errno.EPERM, "setgid chmod denied")
            chmod(path, mode, **kwargs)

        with patch.object(os, "chmod", restrict):
            result = self._fail_second_op()
        self.assertEqual(len(denied), 2)
        self.assertIn("rolled back", result["error"])
        self.assertEqual((self.skill / "SKILL.md").read_text(), "original")
        self.assertEqual(list(self.scratch.iterdir()), [])

    def test_read_only_partial_restore(self) -> None:
        """A failed restore must leave the edited skill and a usable recovery snapshot."""
        assets = self.skill / "assets"
        assets.mkdir()
        (assets / "data").write_text("original")
        assets.chmod(0o555)
        (self.skill / "SKILL.md").write_text("original")
        copy = skill_snapshot.copytree

        def partial_restore(source: Path, target: Path, *, symlinks: bool) -> Path:
            if source == self.skill:
                return copy(source, target, symlinks=symlinks)
            copied = target / "assets"
            shutil.copytree(source / "assets", copied)
            self.assertFalse(os.access(copied, os.W_OK))
            self.assertEqual((copied / "data").read_text(), "original")
            raise OSError(errno.ENOSPC, "disk full")

        with patch.object(skill_snapshot, "copytree", partial_restore):
            result = self._fail_second_op()
        self.assertIn("ROLLBACK FAILED", result["error"])
        self.assertIn("disk full", result["error"])
        self.assertEqual((self.skill / "SKILL.md").read_text(), "edited")
        (holder,) = self.scratch.iterdir()
        self.assertEqual((holder / "skill/SKILL.md").read_text(), "original")
        self.assertEqual((holder / "skill/assets/data").read_text(), "original")


unittest.main(verbosity=2)
