"""Exercise the public Hermes batch API in a disposable managed profile."""

import json
import os
import stat
from pathlib import Path

from hermes_cli.config_home import MANAGED_REQUIRED_SUBDIRS
from tools.skill_manager_tool import skill_manage

scratch = Path(os.environ["TMPDIR"]).resolve()
home = Path(os.environ["HERMES_HOME"])
skills = home / "skills"
managed_dirs = [home / subdir for subdir in MANAGED_REQUIRED_SUBDIRS]
if not all(path.resolve().is_relative_to(scratch) for path in (home, skills, *managed_dirs)):
    raise RuntimeError("Expected a disposable Hermes profile under TMPDIR")
for directory in managed_dirs:
    directory.mkdir(exist_ok=True)

name = "rollback-probe"
category = skills / "devops"
skill = category / name
document = skill / "SKILL.md"
content = f"---\nname: {name}\ndescription: Use when testing snapshots. Exercise rollback.\n---\n# Fixture\nOriginal text.\n"


def _batch(*operations: dict[str, str]) -> dict:
    result = json.loads(skill_manage("", "", operations=[{"name": name, **op} for op in operations]))
    assert not list(scratch.glob("skill_batch_*")), result
    assert not list(category.glob(".*.rollback-*")), result
    return result


def _manifest() -> dict:
    entries = {}
    for path in [skill, *skill.rglob("*")]:
        info = path.lstat()
        data = path.readlink() if path.is_symlink() else path.read_bytes() if path.is_file() else None
        entries[path.relative_to(skill)] = (info.st_mode, info.st_uid, info.st_gid, info.st_mtime_ns, data)
    return entries


assert stat.S_IMODE(skills.stat().st_mode) == 0o700
created = _batch({"action": "create", "category": category.name, "content": content})
assert created["success"] and document.is_file(), created
assets = skill / "assets"
assets.mkdir()
(assets / "data").write_bytes(b"original")
(assets / "data").chmod(0o440)
(skill / "link").symlink_to("missing")
assert not any(p.stat().st_mode & stat.S_ISGID for p in (category, skill, assets))

edited = _batch({"action": "patch", "old_string": "Original text.", "new_string": "Edited text."})
assert edited["success"] and "Edited text." in document.read_text(), edited
before = _manifest()
failed = _batch(
    {"action": "patch", "old_string": "Edited text.", "new_string": "Aborted text."},
    {"action": "remove_file", "file_path": "references/missing"},
)
assert not failed["success"] and failed["failed_index"] == failed["completed_before_failure"] == 1, failed
assert _manifest() == before, failed
print("PASS: skill creation, edit and rollback after a failed second operation")
