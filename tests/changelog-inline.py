"""Check inline limits, then render the private ntfy events and legacy fixtures."""

import io
import json
import re
import runpy
import subprocess
import sys
import xml.etree.ElementTree as ET
from datetime import UTC, datetime
from pathlib import Path
from unittest.mock import patch

atom, inline, size = sys.argv[1:]
limit = int(size)
placeholder = "You received a file: attachment.txt"
# nsf's expired file left only this metadata. The body below is synthetic.
legacy = {
    "id": "expired",
    "time": 1797513164,
    "event": "message",
    "title": "NixOS update: nix-shitfucker",
    "message": placeholder,
    "attachment": {
        "name": "attachment.txt",
        "type": "text/plain; charset=utf-8",
        "size": 37401,
        "expires": 1797523964,
        "url": "https://example.invalid/file/expired.txt",
    },
}


def _filter(body: bytes) -> bytes:
    result = subprocess.check_output([sys.executable, inline, size], input=body)
    assert 0 < len(result) < limit, (len(body), len(result))
    result.decode("utf-8")
    return result


header = b"<<< old\n>>> new\nVersion changes:\n[U.] #1 example <beta> &amp; 1 -> 2\n"
row = "[U*] #2 sample  2.0-α -> 3.0-β\n".encode()
footer = b"\nNightly updates:\nwezterm  a -> b\nClosure size: 3461 -> 3011"
for length in (limit - 1, limit, limit + 1, legacy["attachment"]["size"]):
    count, padding = divmod(length - len(header) - len(footer), len(row))
    original = header + row * count + b" " * padding + footer
    result = _filter(original)
    if length < limit:
        assert result == original
    else:
        assert result.startswith(header + row) and result.endswith(footer)
        prefix, missing, suffix = re.split(rb"\n\[\.\.\. (\d+) bytes omitted;[^\n]*\]", result)
        assert original.startswith(prefix) and suffix == footer
        assert int(missing) == length - len(prefix) - len(suffix)
assert b"omitted" in _filter("☃".encode() * limit)
assert _filter(b"a\xffb").decode() == "a\ufffdb"

current = {"id": "inline", "time": legacy["time"] + 1, "event": "message", "title": "A & B", "message": result.decode()}
control = dict(current, id="control", time=current["time"] + 1, message="Change: <tag> & \x1b")
stream = b"\n".join(json.dumps(m).encode() for m in (legacy, current, control))
with patch("urllib.request.urlopen", return_value=io.BytesIO(stream)) as fetch:
    runpy.run_path(atom)
fetch.assert_called_once()
# Both XML documents are generated from local fixtures, never a live feed.
feed = ET.parse("feed.atom").getroot()
assert feed.tag == "{http://www.w3.org/2005/Atom}feed"
assert feed.findtext("{*}author/{*}name")
feed_id = feed.findtext("{*}id")
assert feed_id.startswith("https://") and feed.find("{*}link[@rel='self']").get("href") == feed_id
sanitized, new, old = feed.findall("{*}entry")
assert "".join(ET.fromstring(sanitized.findtext("{*}content")).itertext()) == "Change: <tag> & \ufffd"
assert old.findtext("{*}id") == f"{feed_id}#expired"
assert old.findtext("{*}updated") == "2026-12-17T13:12:44Z"
content = old.findtext("{*}content")
assert placeholder not in content and "nixos-upgrade" in content, content
assert new.findtext("{*}title") == current["title"]
assert "".join(ET.fromstring(new.findtext("{*}content")).itertext()) == current["message"]

last_feed = Path("feed.atom").read_bytes()
with patch("urllib.request.urlopen", side_effect=TimeoutError):
    try:
        runpy.run_path(atom)
    except TimeoutError:
        pass
    else:
        raise AssertionError("A failed topic poll must not publish an empty feed")
assert Path("feed.atom").read_bytes() == last_feed

stream = Path("events.json").read_bytes()
events = [json.loads(line) for line in stream.splitlines()]
bodies = [p.read_text().rstrip("\n") for p in Path.cwd().glob("*.body")]
assert len(events) == len(bodies) == 12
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
    event = expected.pop(entry.findtext("{*}id"))
    updated = datetime.fromtimestamp(event["time"], tz=UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
    assert entry.findtext("{*}updated") == updated
    assert entry.findtext("{*}title") == event["title"]
    body = ET.fromstring(entry.findtext("{*}content[@type='html']"))
    assert body.tag == "pre" and "".join(body.itertext()) == event["message"]
    if "Nightly updates:" in event["message"]:
        assert any(s.text == "Nightly updates:" for s in body.findall("span[@style='font-weight:bold']"))
    if "warning" in event["tags"]:
        assert event["title"] == "NixOS upgrade failed: nix-media-docker"
        assert "Upgrade attempt:" in event["message"] and "-link" not in event["message"]
    else:
        assert event["title"] == "NixOS update: nix-media-docker"
        assert "Closure size:" in event["message"]
