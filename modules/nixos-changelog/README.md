# NixOS upgrade feed

`roles.nixos-changelog.enable` defaults to `true`. Hosts with `system.autoUpgrade.enable` post to `ntfyUrl` and `ntfyTopic`
under that role. Only `nix-media-docker` enables `atomFeed.enable`. It polls 30 days of messages every 15 minutes and
atomically replaces `feed.atom` in `atomFeed.feedDir` after a successful poll. A failed poll leaves the previous file in
place.

## Upgrade results

The `nixos-upgrade.service` hooks record the selected profile, UTC start time and systemd invocation ID in
`/var/lib/nixos-upgrade-report`. Reporting is best effort and does not change the upgrade result. Direct
`nixos-rebuild` and `nrb` calls run outside this service.

- **Success:** compare the before and after generations with `nvd`. No change of profile, no matching snapshot, or no package version changes, additions or removals means no post.
- **Failure:** post the service result, exit status if available, and the invocation-specific `journalctl` command instead
  of a diff. The last 100 journal records for the invocation supply at most one allowlisted fragment (120 bytes).
  A specific cause takes priority over a builder exit code. If neither matches, the entry says no safe excerpt is available.
- **Recovery:** if a failed activation selects a new generation, keep the previous baseline across incomplete attempts.
  Use it only while it exists and the failed generation remains selected. Starting an upgrade on a different generation
  discards that baseline, even if the upgrade fails.

Each generation records flake versions in `etc/nixos-changelog/nightlies.json`. Both versions must match before grouping
`wezterm`, `wezterm-headless`, `wezterm-terminfo`, or nightly `neovim`, `neovim-unwrapped` and `tree-sitter-*-neovim`.
Paired additions and removals can represent a revision change. Unpaired rows, stable packages and transitions without both
manifests stay in the ordinary diff. Nightly-only changes still produce an entry.

`nvd` lists changes in the number of copies of a package under `Version changes:`. If the versions and selection
state are unchanged, the report moves those rows to `Same-version count changes:` after the nightly updates.
Adding or removing a version still counts as a version change.

## Transport and identity

`common/ntfy.nix` sets the server and publisher limit to 32,768 bytes.
[ntfy treats equality as reaching the limit](https://github.com/binwiederhier/ntfy/blob/v2.38.3/util/peek.go#L24-L37),
so the final UTF-8 body must fit in 32,767 bytes. Oversized reports show the original `nvd` category counts, including
rows grouped as nightlies, and identify the count-only subset. The preview prioritizes version changes, additions,
removals, then selection changes. Nightly package labels and count-only rows use the remaining space, in that order.
It retains the profile paths, omitted byte count and compact nightly and closure summaries. Run `nvd diff OLD NEW` on
the named host while both profile links exist to see the complete diff. The reader never follows attachment URLs.
For old file-only entries, it suggests checking the host journal.

Atom entries use the ntfy publication time in UTC for both `published` and `updated`, not the poll time. The feed URL
is the feed ID; each entry appends `#` and the ntfy message ID. Separate attempts have separate IDs even within the same second.

## Verification

```sh
nix build -L --no-link --override-input priv ./priv .#checks.x86_64-linux.nixos-changelog
```

The check uses disposable profiles, fixture `nvd` and journal output, the generated notifier, a private ntfy Unix socket,
and the generated Atom reader. It compares the posted bodies with the polled messages and decoded HTML, including the size
boundary, expired attachments, failures, rollback, recovery and no-ops. It does not start an upgrade or contact the live
topic.

## Rendered examples

Mixed update from disposable generations:

```text
NixOS update: nix-shitfucker
2026-12-22T19:25:13Z
<<< profiles/system-1023-link
>>> profiles/system-1024-link
Version changes:
[U*]  #1  immich            3.4.3 -> 4.0.0
Nightly updates:
WezTerm: 20261218-121945-e832d45d -> 20261221-010340-d3ea91de
  [U*] #2 wezterm, [U*] #3 wezterm-headless, [U*] #4 wezterm-terminfo
Neovim: feaccca -> b309885
  [R-] #1 -> [A+] #1 neovim-unwrapped, [R-] #2 -> [A+] #2 tree-sitter-c-neovim
Closure size: 7 -> 7 (7 paths added, 7 paths removed, delta +0, disk usage +0B).
```

Failure from the same test:

```text
NixOS upgrade failed: nix-shitfucker
2026-12-22T19:25:15Z
Upgrade attempt: 2026-12-22T19:25:15Z (exit-code 17)
No space left on device
Check: journalctl _SYSTEMD_INVOCATION_ID=3721fec057094a2da593759c8c5c3261
```
