"""Check inline limits, then render the private ntfy events and legacy fixtures."""

import io
import json
import re
import runpy
import socket
import subprocess
import sys
import xml.etree.ElementTree as ET
from datetime import UTC, datetime
from http.client import HTTPResponse, IncompleteRead
from pathlib import Path
from unittest.mock import patch

atom, changelog, size = sys.argv[1:]
limit = int(size)
placeholder = "You received a file: attachment.txt"
# nsf's expired file left only this metadata. The body below is synthetic.
legacy_time = 1797513164
legacy_size = 37401
legacy = {
    "id": "expired",
    "time": legacy_time,
    "event": "message",
    "title": "NixOS update: nix-shitfucker",
    "message": placeholder,
    "attachment": {
        "name": "attachment.txt",
        "type": "text/plain; charset=utf-8",
        "size": legacy_size,
        "expires": 1797523964,
        "url": "https://example.invalid/file/expired.txt",
    },
}


def _filter(body: bytes) -> bytes:
    result = subprocess.check_output([sys.executable, changelog, "old", "new", size], input=body)
    assert 0 < len(result) < limit, (len(body), len(result))
    result.decode("utf-8")
    return result


def _required_text(element: ET.Element, name: str) -> str:
    text = element.findtext(f"{{*}}{name}")
    assert text, f"Missing {name} in {element.tag}"
    return text


profiles = b"<<< old\n>>> new\n"
header = b"Version changes:\n[U.] #1 example <beta> &amp; 1 -> 2\n"
row = "[U*] #2 sample  2.0-α -> 3.0-β\n".encode()
footer = b"\nClosure size: 3461 -> 3011"
for length in (limit - 1, limit, limit + 1, legacy_size):
    count, padding = divmod(length - len(profiles + header + footer), len(row))
    original = profiles + header + row * count + b" " * padding + footer
    result = _filter(original)
    if length < limit:
        assert result == original
    else:
        summary = f"Version changes: {count + 1} | Added packages: 0 | Removed packages: 0\n".encode()
        assert result.startswith(profiles + summary + header + row)
        prefix, missing, suffix = re.split(rb"\n\[\.\.\. (\d+) bytes omitted;[^\n]*\]", result)
        kept = prefix.replace(summary, b"", 1)
        assert original.startswith(kept) and suffix == footer
        assert int(missing) == length - len(kept) - len(suffix)
long_row = b"Version changes:\n[U.] #1 huge 1 -> " + "☃".encode() * limit
fragment, missing, _ = re.split(rb"\n\[\.\.\. (\d+) bytes omitted;", _filter(long_row).split(b"\n", 1)[1])
assert fragment.startswith(long_row[:80]) and long_row.startswith(fragment)
assert len(fragment) + int(missing) == len(long_row)
assert _filter(header + b"a\xffb").endswith("a\ufffdb".encode())

updated = b"[U.] #1 update 1 -> 2\n"
added = b"[A+] #1 addition 1\n"
removed = b"[R-] #1 removal 1\n"
for updates, additions in ((1, 1), (1, limit // len(added)), (limit // len(updated), 1)):
    diff = b"Removed packages:\n" + removed * (limit // len(removed))
    diff += b"Added packages:\n" + added * additions + b"Version changes:\n" + updated * updates
    preview = _filter(profiles + diff + footer)
    assert updated in preview
    assert (added in preview) == (updates == 1)
    assert (removed in preview) == (updates == additions == 1)
    assert preview.endswith(footer)

current = {"id": "inline", "time": legacy_time + 1, "event": "message", "title": "A & B", "message": result.decode()}
control = dict(current, id="control", time=legacy_time + 2, message="Change: <tag> & \x1b")
stream = b"\n".join(json.dumps(m).encode() for m in (legacy, current, control))
with patch("urllib.request.urlopen", return_value=io.BytesIO(stream)) as fetch:
    runpy.run_path(atom)
fetch.assert_called_once()
# All XML and nested HTML come from local fixtures, never a live feed.
feed = ET.parse("feed.atom").getroot()
assert feed.tag == "{http://www.w3.org/2005/Atom}feed"
assert feed.findtext("{*}author/{*}name")
feed_id = _required_text(feed, "id")
link = feed.find("{*}link[@rel='self']")
assert link is not None and feed_id.startswith("https://") and link.get("href") == feed_id
sanitized, new, old = feed.findall("{*}entry")
assert "".join(ET.fromstring(_required_text(sanitized, "content")).itertext()) == "Change: <tag> & \ufffd"
assert old.findtext("{*}id") == f"{feed_id}#expired"
assert old.findtext("{*}updated") == "2026-12-17T13:12:44Z"
assert old.findtext("{*}published") == "2026-12-17T13:12:44Z"
content = _required_text(old, "content")
assert placeholder not in content and "nixos-upgrade" in content, content
assert new.findtext("{*}title") == current["title"]
assert "".join(ET.fromstring(_required_text(new, "content")).itertext()) == current["message"]

last_feed = Path("feed.atom").read_bytes()
with patch("urllib.request.urlopen", side_effect=TimeoutError):
    try:
        runpy.run_path(atom)
    except TimeoutError:
        pass
    else:
        raise AssertionError("A failed topic poll must not publish an empty feed")
assert Path("feed.atom").read_bytes() == last_feed

# An interrupted poll can end on a valid JSON boundary, even in the middle of a feed.
record = json.dumps(legacy).encode() + b"\n"
for framing, payload in (
    (b"Content-Length: %d" % (len(record) + 1), record),
    (b"Transfer-Encoding: chunked", b"%x\r\n" % len(record) + record + b"\r\n"),
):
    sender, receiver = socket.socketpair()
    with sender, receiver, HTTPResponse(receiver) as response:
        sender.sendall(b"HTTP/1.1 200 OK\r\n" + framing + b"\r\n\r\n" + payload)
        sender.shutdown(socket.SHUT_WR)
        response.begin()
        with patch("urllib.request.urlopen", return_value=response):
            try:
                runpy.run_path(atom)
            except IncompleteRead:
                pass
            else:
                raise AssertionError(f"Accepted an incomplete poll: {framing!r}")
    assert Path("feed.atom").read_bytes() == last_feed

with patch("urllib.request.urlopen", return_value=io.BytesIO()):
    runpy.run_path(atom)
assert not ET.parse("feed.atom").findall("{*}entry")

stream = Path("events.json").read_bytes()
events = [json.loads(line) for line in stream.splitlines()]
bodies = [p.read_text().rstrip("\n") for p in Path.cwd().glob("*.body")]
assert len(events) == len(bodies) == 15
assert sorted(m["message"] for m in events) == sorted(bodies)
assert all("attachment" not in m and 0 < len(m["message"].encode()) < limit for m in events)
with patch("urllib.request.urlopen", return_value=io.BytesIO(stream)) as fetch:
    runpy.run_path(atom)
fetch.assert_called_once_with("http://localhost/nixos-changelog/json?poll=1&since=43200m", timeout=10)
feed = ET.parse("feed.atom").getroot()
entries = feed.findall("{*}entry")
expected = {f"{feed_id}#{m['id']}": m for m in events}
assert len(entries) == len(expected) == len(events)
assert feed.findtext("{*}updated") == entries[0].findtext("{*}updated")
for entry in entries:
    event = expected.pop(_required_text(entry, "id"))
    published = datetime.fromtimestamp(event["time"], tz=UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
    assert entry.findtext("{*}published") == published
    assert entry.findtext("{*}updated") == published
    assert entry.findtext("{*}title") == event["title"]
    body = ET.fromstring(_required_text(entry, "content[@type='html']"))
    assert body.tag == "pre" and "".join(body.itertext()) == event["message"]
    if "Nightly updates:" in event["message"]:
        assert any(s.text == "Nightly updates:" for s in body.findall("span[@style='font-weight:bold']"))
    if "warning" in event["tags"]:
        assert event["title"] == "NixOS upgrade failed: nix-media-docker"
        assert "Upgrade attempt:" in event["message"] and "-link" not in event["message"]
    else:
        assert event["title"] == "NixOS update: nix-media-docker"
        assert "Closure size:" in event["message"]
