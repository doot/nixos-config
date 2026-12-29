"""Format a generation diff for ntfy without converting it to an attachment."""

import json
import re
import sys
from dataclasses import dataclass
from enum import StrEnum
from itertools import pairwise
from pathlib import Path


class Category(StrEnum):
    """nvd sections in preview priority order."""

    VERSIONS = "Version changes:"
    ADDED = "Added packages:"
    REMOVED = "Removed packages:"
    SELECTION = "Selection state changes:"


@dataclass(frozen=True)
class Nightly:
    """A package family with a verified change between generation manifests.

    :ivar name: Family label for the notification.
    :ivar packages: Package names belonging to this family.
    :ivar before: Previous flake version.
    :ivar after: Selected flake version.
    """

    name: str
    packages: re.Pattern[str]
    before: str
    after: str

    @staticmethod
    def _manifest(profile: Path) -> dict[str, str]:
        try:
            value = json.loads((profile / "etc/nixos-changelog/nightlies.json").read_bytes())
        except (OSError, ValueError):
            return {}
        if not isinstance(value, dict):
            return {}
        return {key: version for key, version in value.items() if isinstance(version, str) and version}

    @classmethod
    def between(cls, old: Path, new: Path) -> tuple["Nightly", ...]:
        """Select only transitions verified at both ends.

        :param old: Previous profile.
        :param new: Selected profile.
        :returns: Families eligible for grouping.
        """
        before, after = cls._manifest(old), cls._manifest(new)
        families = {
            "WezTerm": re.compile(r"wezterm(?:-headless|-terminfo)?"),
            "Neovim": re.compile(r"neovim(?:-unwrapped)?|tree-sitter-\S+-neovim"),
        }
        changes = []
        for name, pattern in families.items():
            key = name.lower()
            if key in before and key in after and before[key] != after[key]:
                changes.append(cls(name, pattern, before[key], after[key]))
        return tuple(changes)


_ROW = re.compile(r"(\[[UDCAR][.*+-]\])\s+(#\d+)\s+(\S+)\s+(\S+)(?: -> (\S+))?")


def _group_nightlies(lines: list[str], families: tuple[Nightly, ...]) -> tuple[set[int], str]:
    groups: dict[Nightly, list[str]] = {}
    added: dict[str, tuple[int, str]] = {}
    moved: set[int] = set()
    for i, line in enumerate(lines):
        row = _ROW.fullmatch(line)
        if not row:
            continue
        status, number, name, before, after = row.groups()
        label = f"{status} {number}"
        if before == "<none>":
            # nvd leaves a revision starting with a letter in the package name.
            name, _, before = name.rpartition("-")
        family = next((f for f in families if f.packages.fullmatch(name)), None)
        if not family:
            continue
        if status.startswith("[A"):
            if before == family.after:
                added[name] = i, label
            continue
        if before != family.before:
            continue
        if status.startswith("[R") and name in added:
            index, addition = added.pop(name)
            moved.add(index)
            label += f" -> {addition}"
        elif after != family.after:
            continue
        moved.add(i)
        groups.setdefault(family, []).append(f"{label} {name}")

    footer = ["Nightly updates:"] if groups else []
    for family, packages in groups.items():
        footer.extend((f"{family.name}: {family.before} -> {family.after}", "  " + packages[0]))
        for package in packages[1:]:
            combined = f"{footer[-1]}, {package}"
            if len(combined) <= 100:
                footer[-1] = combined
            else:
                footer.append("  " + package)
    return moved, "\n".join(footer)


@dataclass(frozen=True)
class Section:
    """One nvd category before and after grouping.

    :ivar category: Source heading.
    :ivar total: Original package count, including grouped rows.
    :ivar rows: Ungrouped lines in source order.
    """

    category: Category
    total: int
    rows: tuple[str, ...]

    def blocks(self) -> tuple[str, ...]:
        """Keep the heading with its first row so a preview cannot end on an empty heading.

        :returns: Display units in source order.
        """
        if not self.rows:
            return ()
        return (f"{self.category}\n{self.rows[0]}", *self.rows[1:])


@dataclass(frozen=True)
class Changelog:
    """Report components retained independently of their presentation.

    :ivar header: Generation paths for retrieving the full diff.
    :ivar sections: Package categories in source order.
    :ivar nightlies: Grouped nightly updates.
    :ivar closure: Closure size summary.
    """

    header: str
    sections: tuple[Section, ...]
    nightlies: str
    closure: str

    @classmethod
    def parse(cls, diff: str, families: tuple[Nightly, ...]) -> "Changelog":
        """Separate nvd sections without losing unrecognized package lines.

        :param diff: Uncolored nvd output.
        :param families: Verified nightly transitions.
        :returns: Report with matched rows moved into the nightly summary.
        """
        body, marker, tail = diff.partition("\nClosure size:")
        lines = body.split("\n")
        moved, nightlies = _group_nightlies(lines, families if marker else ())
        starts = [i for i, line in enumerate(lines) if line in Category]
        starts.append(len(lines))
        sections = []
        for start, end in pairwise(starts):
            rows = tuple(lines[i] for i in range(start + 1, end) if i not in moved)
            total = sum(line.startswith("[") for line in lines[start + 1 : end])
            sections.append(Section(Category(lines[start]), total, rows))
        return cls("\n".join(lines[: starts[0]]), tuple(sections), nightlies, marker.removeprefix("\n") + tail)

    def _preview(self, budget: int) -> bytes:
        sections = {section.category: section for section in self.sections}
        preview = bytearray()
        for category in Category:
            if category not in sections:
                continue
            for block in sections[category].blocks():
                row = ("\n" + block if preview else block).encode()
                if len(preview) + len(row) > budget:
                    if not preview:
                        # Preserve a useful prefix even when the first row alone is too large.
                        return row[:budget].decode(errors="ignore").encode()
                    return bytes(preview)
                preview.extend(row)
        return bytes(preview)

    def render(self, limit: int) -> bytes:
        """Keep full reports in source order and prioritize updates in previews.

        :param limit: Exclusive ntfy attachment threshold in bytes.
        :returns: UTF-8 notification body.
        :raises ValueError: If the profile header and omission notice cannot fit.
        """
        rows = "\n".join(block for section in self.sections for block in section.blocks())
        full = "\n".join(filter(None, (self.header, rows, self.nightlies, self.closure))).encode()
        if len(full) < limit:
            return full

        totals = {section.category: section.total for section in self.sections}
        counts = " | ".join(f"{category} {totals.get(category, 0)}" for category in Category if category != Category.SELECTION or category in totals)
        header = (self.header + "\n").encode() if self.header else b""
        summary = counts.encode() + b"\n"
        notice = b"\n[... %d bytes omitted; run nvd diff on the profiles above for the full changelog ...]"
        # ntfy treats equality as an attachment. Reserve the widest possible byte count.
        budget = limit - 1 - len(header + summary + notice % len(full))
        if budget < 0:
            raise ValueError("ntfy limit is too small for a changelog summary")
        footer = b""
        for part in (self.closure, self.nightlies):
            encoded = b"\n" + part.encode()
            if part and len(encoded) + len(footer) <= budget // 2:
                footer = encoded + footer

        preview = self._preview(budget - len(footer))
        omitted = len(full) - len(header) - len(preview) - len(footer)
        return header + summary + preview + notice % omitted + footer


@dataclass(frozen=True)
class ChangelogService:
    """Prepare notifications for one upgrade attempt.

    :ivar old: Baseline profile.
    :ivar new: Selected profile.
    :ivar limit: Exclusive ntfy message size limit in bytes.
    """

    old: Path
    new: Path
    limit: int

    def format(self, diff: bytes) -> bytes:
        """Build a notification from the diff and its two generation manifests.

        :param diff: Raw nvd output, possibly containing invalid UTF-8.
        :returns: Inline report, or no bytes for a closure-only change.
        :raises ValueError: If the configured limit cannot hold the summary.
        """
        report = Changelog.parse(diff.decode(errors="replace"), Nightly.between(self.old, self.new))
        if not any(section.category != Category.SELECTION for section in report.sections):
            return b""
        return report.render(self.limit)


if __name__ == "__main__":
    service = ChangelogService(Path(sys.argv[1]), Path(sys.argv[2]), int(sys.argv[3]))
    sys.stdout.buffer.write(service.format(sys.stdin.buffer.read()))
