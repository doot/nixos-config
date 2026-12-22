"""Keep the formatted changelog in ntfy's message cache, not its temporary file cache."""

import sys


def _inline(data: bytes, limit: int) -> bytes:
    # ntfy treats invalid UTF-8 and bodies exactly at the limit as attachments.
    data = data.decode("utf-8", errors="replace").encode("utf-8")
    if len(data) < limit:
        return data

    notice = b"\n[... %d bytes omitted; run nvd diff on the profiles above for the full changelog ...]"
    budget = limit - 1 - len(notice % len(data))
    if budget <= 0:
        raise ValueError("ntfy message limit is too small for a changelog summary")

    footer = b""
    for heading in (b"\nNightly updates:\n", b"\nClosure size:"):
        start = data.rfind(heading)
        if start >= 0 and len(data) - start <= budget // 2:
            footer = data[start:]
            break

    prefix = data[: budget - len(footer)]
    # Prefer complete rows, but keep a useful preview even for one very long row.
    end = prefix.rfind(b"\n", len(prefix) // 2)
    if end >= 0:
        prefix = prefix[:end]
    else:
        prefix = prefix.decode("utf-8", errors="ignore").encode("utf-8")
    omitted = len(data) - len(prefix) - len(footer)
    return prefix + notice % omitted + footer


if __name__ == "__main__":
    sys.stdout.buffer.write(_inline(sys.stdin.buffer.read(), int(sys.argv[1])))
