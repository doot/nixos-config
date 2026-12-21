"""Exercise the patched snapshot module without loading the Hermes gateway."""

import errno
import os
import shutil
import stat
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

module = Path(sys.argv.pop(1)).resolve(strict=True)
sys.path.extend([str(module.parent), os.environ["src"]])
# Only external SKILL.md writes need utils, which imports a third-party YAML parser.
with patch.dict(sys.modules, utils=SimpleNamespace(atomic_write_bytes=None)):
    import skill_manager_batch as batch

if not module.samefile(batch.__file__):
    raise RuntimeError(f"Expected {module}, imported {batch.__file__}")


class SkillSnapshots(unittest.TestCase):
    """Check permission decisions and failed restores in disposable trees."""

    def setUp(self) -> None:
        """Keep the live and scratch parents distinct for ACL selection."""
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.skill = root / "live" / "skill"
        self.scratch = root / "scratch"
        self.skill.mkdir(mode=0o700, parents=True)
        self.scratch.mkdir()

    def _inherit_setgid(self) -> Mock:
        # Nix builders can prohibit setgid and lack extended attribute support.
        lstat = Path.lstat

        def inherited(path: Path) -> SimpleNamespace:
            info = lstat(path)
            return SimpleNamespace(st_mode=info.st_mode | stat.S_ISGID, st_uid=info.st_uid, st_gid=info.st_gid, st_mtime_ns=info.st_mtime_ns)

        self.enterContext(patch.object(Path, "lstat", inherited))
        return self.enterContext(patch.object(os, "listxattr", return_value=[]))

    def test_eperm_requires_matching_metadata(self) -> None:
        """A denied chmod is harmless only if the inherited mode already matches."""
        self._inherit_setgid()
        denied = PermissionError(errno.EPERM, "setgid chmod denied")
        with patch.object(os, "chmod", side_effect=denied) as chmod:
            batch._copy_skill_tree(self.skill, self.scratch / "match")
            chmod.assert_called_once()

        self.skill.chmod(0o500)
        with patch.object(os, "chmod", side_effect=denied), self.assertRaises(PermissionError) as error:
            batch._copy_skill_tree(self.skill, self.scratch / "mismatch")
        self.assertIs(error.exception, denied)

    def test_default_acl_on_either_parent(self) -> None:
        """Different inheritance rules require the standard copier."""
        listxattr = self._inherit_setgid()
        snap = self.scratch / "skill"
        snap.mkdir()
        for restoring, src, dst in ((False, self.skill, self.scratch / "copy"), (True, snap, self.skill.parent / "restored")):
            for parent in (src.parent, dst.parent):
                with self.subTest(restoring=restoring, parent=parent), patch.object(shutil, "copytree") as copy:
                    listxattr.side_effect = lambda path, acl=parent, **kw: ["system.posix_acl_default"] if path == acl else []
                    batch._copy_skill_tree(src, dst, restoring=restoring)
                    copy.assert_called_once_with(src, dst, symlinks=True)

    def test_read_only_partial_restore(self) -> None:
        """A failed restore must put the edited skill back and preserve the snapshot."""
        snap = self.scratch / "skill"
        assets = snap / "assets"
        assets.mkdir(parents=True)
        (assets / "data").write_text("original")
        assets.chmod(0o555)
        (self.skill / "SKILL.md").write_text("edited")
        full = OSError(errno.ENOSPC, "disk full")

        def partial_restore(source: Path, target: Path, *, restoring: bool) -> None:
            self.assertTrue(restoring)
            copied = target / "assets"
            shutil.copytree(source / "assets", copied)
            self.assertFalse(os.access(copied, os.W_OK))
            self.assertEqual((copied / "data").read_text(), "original")
            raise full

        with patch.object(batch, "_copy_skill_tree", partial_restore), self.assertRaises(OSError) as error:
            batch._restore_snapshot(self.skill, snap, self.skill)
        self.assertIs(error.exception, full)
        self.assertEqual((self.skill / "SKILL.md").read_text(), "edited")
        self.assertEqual((assets / "data").read_text(), "original")
        self.assertEqual(list(self.skill.parent.iterdir()), [self.skill])


unittest.main(verbosity=2)
