"""Format a generation diff for ntfy without converting it to an attachment."""

import json
import re
import sys
from collections.abc import Iterator
from dataclasses import dataclass
from enum import StrEnum
from itertools import pairwise
from pathlib import Path

_ROW = re.compile(r"(\[[UDCAR][.*+-]\])\s+(#\d+)\s+(\S+)\s+(.+?)(?: -> (.+))?")
_COPY_COUNT = re.compile(r" x(?:[2-9]|[1-9]\d+)(?=, |$)")
_NIGHTLY_FAMILIES = (
    ("WezTerm", re.compile(r"wezterm(?:-headless|-terminfo)?")),
    ("Neovim", re.compile(r"neovim(?:-unwrapped)?|tree-sitter-\S+-neovim")),
)
_LABEL_LINE_WIDTH = 100
_OMISSION_NOTICE = b"[... %d bytes omitted; run nvd diff on the profiles above for the full changelog ...]"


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
        changes = []
        for name, pattern in _NIGHTLY_FAMILIES:
            key = name.lower()
            if key in before and key in after and before[key] != after[key]:
                changes.append(cls(name, pattern, before[key], after[key]))
        return tuple(changes)


@dataclass(frozen=True)
class NightlyGroup:
    """A verified transition and its optional package details.

    :ivar family: Nightly versions matched in the diff.
    :ivar packages: Matched package labels in source order.
    """

    family: Nightly
    packages: tuple[str, ...]

    @classmethod
    def from_rows(cls, lines: list[str], families: tuple[Nightly, ...]) -> tuple[set[int], tuple["NightlyGroup", ...]]:
        """Group package rows that match a verified transition at both ends.

        :param lines: Uncolored nvd output without the closure summary.
        :param families: Verified transitions between the two profiles.
        :returns: Matched row indices and the groups that replace them.
        """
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

        return moved, tuple(cls(family, tuple(packages)) for family, packages in groups.items())

    def labels(self) -> Iterator[bytes]:
        """Wrap between packages so each label can be included or omitted intact.

        :returns: UTF-8 labels including their separators.
        """
        width = 0
        for package in self.packages:
            size = len(package) + 2
            wrap = not width or width + size > _LABEL_LINE_WIDTH
            yield (("\n  " if wrap else ", ") + package).encode()
            width = size if wrap else width + size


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
    :ivar count_changes: Rows where only the number of copies of existing versions changed.
    :ivar closure: Closure size summary.
    """

    header: str
    sections: tuple[Section, ...]
    nightlies: tuple[NightlyGroup, ...]
    count_changes: tuple[str, ...]
    closure: str

    @staticmethod
    def _count_only(line: str) -> bool:
        row = _ROW.fullmatch(line)
        if not row:
            return False
        status, _, _, before, after = row.groups()
        if status not in ("[C.]", "[C*]") or not after or before == after:
            return False
        return _COPY_COUNT.sub("", before) == _COPY_COUNT.sub("", after)

    @classmethod
    def parse(cls, diff: str, families: tuple[Nightly, ...]) -> "Changelog":
        """Separate nvd sections without losing unrecognized package lines.

        :param diff: Uncolored nvd output.
        :param families: Verified nightly transitions.
        :returns: Report with nightly updates and count-only changes grouped separately.
        """
        body, marker, tail = diff.partition("\nClosure size:")
        lines = body.split("\n")
        moved, nightlies = NightlyGroup.from_rows(lines, families if marker else ())
        starts = [i for i, line in enumerate(lines) if line in Category]
        starts.append(len(lines))
        sections = []
        count_changes = []
        for start, end in pairwise(starts):
            category = Category(lines[start])
            rows = []
            for i in range(start + 1, end):
                if i in moved:
                    continue
                if marker and category == Category.VERSIONS and cls._count_only(lines[i]):
                    count_changes.append(lines[i])
                else:
                    rows.append(lines[i])
            total = sum(line.startswith("[") for line in lines[start + 1 : end])
            sections.append(Section(category, total, tuple(rows)))
        return cls("\n".join(lines[: starts[0]]), tuple(sections), nightlies, tuple(count_changes), marker.removeprefix("\n") + tail)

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

    @staticmethod
    def _join(*parts: bytes) -> bytes:
        return b"\n".join(filter(None, parts))

    def _footer(self, detail_budget: int = sys.maxsize) -> bytes:
        chunks = [b"Nightly updates:"] if self.nightlies else []
        for group in self.nightlies:
            family = group.family
            chunks.append(f"\n{family.name}: {family.before} -> {family.after}".encode())
            for label in group.labels():
                if len(label) > detail_budget:
                    break
                chunks.append(label)
                detail_budget -= len(label)
        counts = [f"Same-version count changes: {len(self.count_changes)}".encode()] if self.count_changes else []
        for line in self.count_changes:
            row = f"\n{line}".encode()
            if len(row) > detail_budget:
                break
            counts.append(row)
            detail_budget -= len(row)
        return self._join(b"".join(chunks), b"".join(counts), self.closure.encode())

    def render(self, limit: int) -> bytes:
        """Keep full reports in source order and prioritize updates in previews.

        :param limit: Exclusive ntfy attachment threshold in bytes.
        :returns: UTF-8 notification body.
        :raises ValueError: If the required summary and omission notice cannot fit.
        """
        header = self.header.encode()
        rows = "\n".join(block for section in self.sections for block in section.blocks()).encode()
        full = self._join(header, rows, self._footer())
        if len(full) < limit:
            return full

        totals = {section.category: section.total for section in self.sections}
        counts = []
        for category in Category:
            if category == Category.SELECTION and category not in totals:
                continue
            count = f"{category} {totals.get(category, 0)}"
            if category == Category.VERSIONS and self.count_changes:
                count += f" ({len(self.count_changes)} count-only)"
            counts.append(count)
        summary = self._join(header, " | ".join(counts).encode())
        compact = self._footer(0)
        # ntfy treats equality as an attachment. Reserve the widest possible byte count.
        budget = limit - 1 - len(self._join(summary, _OMISSION_NOTICE % len(full), compact))
        if budget < 0:
            raise ValueError("ntfy limit is too small for a changelog summary")

        preview = self._preview(max(0, budget - 1))
        if preview:
            budget -= len(preview) + 1
        footer = self._footer(budget)
        omitted = len(full) - len(self._join(header, preview, footer))
        return self._join(summary, preview, _OMISSION_NOTICE % omitted, footer)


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
