"""Group recurring flake updates before posting the nvd diff to ntfy."""

import json
import re
import sys
from pathlib import Path

FAMILIES = {
    "WezTerm": re.compile(r"wezterm(?:-headless|-terminfo)?"),
    "Neovim": re.compile(r"neovim(?:-unwrapped)?|tree-sitter-\S+-neovim"),
}
ROW = re.compile(r"(\[[UDCAR][.*+-]\])\s+(#\d+)\s+(\S+)\s+(\S+)(?: -> (\S+))?")
HEADINGS = {"Version changes:", "Added packages:", "Removed packages:"}


def _versions(profile: Path) -> dict[str, str]:
    try:
        versions = json.loads((profile / "etc/nixos-changelog/nightlies.json").read_text())
    except (OSError, ValueError):
        return {}
    return versions if isinstance(versions, dict) else {}


def _group_rows(lines: list[str], old: dict[str, str], new: dict[str, str]) -> tuple[set[int], dict[str, list[str]]]:
    groups: dict[str, list[str]] = {}
    added: dict[str, tuple[int, str]] = {}
    moved: set[int] = set()
    for i, line in enumerate(lines):
        row = ROW.fullmatch(line)
        if not row:
            continue
        status, number, name, before, after = row.groups()
        label = f"{status} {number}"
        if before == "<none>":
            # nvd leaves a revision starting with a letter in the package name.
            name, _, before = name.rpartition("-")
        family = next((key for key, pattern in FAMILIES.items() if pattern.fullmatch(name)), None)
        if not family:
            continue
        previous, current = old.get(family.lower()), new.get(family.lower())
        if not previous or not current or previous == current:
            continue

        if status.startswith("[A"):
            if before == current:
                added[name] = i, label
            continue
        if before != previous:
            continue
        if status.startswith("[R") and name in added:
            index, addition = added.pop(name)
            moved.add(index)
            label += f" -> {addition}"
        elif after != current:
            continue
        moved.add(i)
        groups.setdefault(f"{family}: {previous} -> {current}", []).append(f"{label} {name}")

    return moved, groups


def _format(diff: str, old: dict[str, str], new: dict[str, str]) -> str:
    body, separator, closure = diff.partition("\nClosure size:")
    if not separator:
        return diff

    lines = body.split("\n")
    moved, groups = _group_rows(lines, old, new)
    if not groups:
        return diff
    regular = [line for i, line in enumerate(lines) if i not in moved]
    for i in reversed(range(len(regular))):
        if regular[i] in HEADINGS and (i + 1 == len(regular) or not regular[i + 1].startswith("[")):
            regular.pop(i)
    regular.append("Nightly updates:")
    for title, packages in groups.items():
        regular.extend((title, "  " + packages[0]))
        for package in packages[1:]:
            combined = f"{regular[-1]}, {package}"
            if len(combined) <= 100:
                regular[-1] = combined
            else:
                regular.append("  " + package)
    return "\n".join(regular) + separator + closure


if __name__ == "__main__":
    sys.stdout.write(_format(sys.stdin.read(), _versions(Path(sys.argv[1])), _versions(Path(sys.argv[2]))))
