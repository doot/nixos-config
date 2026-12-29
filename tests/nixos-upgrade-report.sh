#!/usr/bin/env bash
set -euo pipefail
trap 'echo "Upgrade fixture failed at line $LINENO: $BASH_COMMAND" >&2' ERR

report=$PWD/notify
PROFILES=$PWD/profiles
mkdir "$PROFILES"
ntfy serve --config="$1" --log-level=error &
server=$!
trap 'kill "$server"; wait "$server"' EXIT
curl -qfs --unix-socket ntfy.sock --retry 5 --retry-all-errors --retry-delay 1 --max-time 3 http://localhost/v1/health

select_generation() {
	mkdir -p "$PROFILES/system-$1-link/etc/nixos-changelog"
	printf '{"wezterm":"%s"}\n' "$1" >"$PROFILES/system-$1-link/etc/nixos-changelog/nightlies.json"
	ln -sfn "system-$1-link" "$PROFILES/system"
}

nvd() {
	printf '%s\n' "$*" >>comparisons
	if [[ -e closure-only ]]; then
		printf 'Closure size: 100 -> 100\n'
		return
	fi
	printf '<<< %s\n>>> %s\nVersion changes:\n' "$3" "$4"
	if [[ -f rows ]]; then
		cat rows
	else
		printf '[U.]  #1  example  1 -> 2\n'
	fi
	printf 'Closure size: 100 -> 101\n'
}

curl() {
	[[ $CHANGELOG_URL == http://localhost/nixos-changelog ]] || exit 1
	printf '%s\n' "$*" >>posts
	tee "$INVOCATION_ID.body" | command curl -q --unix-socket ntfy.sock "$@"
}

journalctl() {
	[[ $* == *"_SYSTEMD_INVOCATION_ID=$INVOCATION_ID"* ]] || exit 1
	cat journal
}

export -f nvd curl journalctl

begin() {
	export INVOCATION_ID
	printf -v INVOCATION_ID '%032x' "$1"
	bash -euo pipefail "$report" start
}

finish() {
	SERVICE_RESULT="$1" EXIT_STATUS="$2" bash -euo pipefail "$report" report
}

select_generation 1023
select_generation 1024
begin 1
: >journal
finish exit-code 17
grep -Fq 'Title: NixOS upgrade failed: nix-media-docker' posts
grep -Fq 'exit-code 17' "$INVOCATION_ID.body"
grep -Fq 'No safe error excerpt' "$INVOCATION_ID.body"
grep -Fq "journalctl _SYSTEMD_INVOCATION_ID=$INVOCATION_ID" "$INVOCATION_ID.body"
[[ ! -e comparisons ]]

begin 2
printf 'error: https://private.invalid/?token=not-for-the-feed <secret> & No space left on device\n' >journal
printf 'build output %010000d\n' 1 >>journal
printf 'error: builder failed with exit code 1\n' >>journal
finish exit-code 18
[[ $(wc -l <posts) == 2 && ! -e comparisons ]]
grep -Fq 'No space left on device' "$INVOCATION_ID.body"
grep -Fq 'exit-code 18' "$INVOCATION_ID.body"
grep -Eq '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z' "$INVOCATION_ID.body"
[[ $(wc -c <"$INVOCATION_ID.body") -lt 512 ]]
if grep -Eq 'private|token|secret|[<>&]|build output|Version changes:' "$INVOCATION_ID.body"; then exit 1; fi

begin 3
select_generation 1027
finish success 0
[[ $(<comparisons) == "--color=never diff $PROFILES/system-1024-link $PROFILES/system-1027-link" ]]
grep -Fq 'Title: NixOS update: nix-media-docker' posts
grep -Fq 'Version changes:' "$INVOCATION_ID.body"

begin 4
finish success 0
[[ $(wc -l <posts) == 3 && $(wc -l <comparisons) == 1 ]]

begin 5
select_generation 1028
finish success 0
[[ $(tail -1 comparisons) == "--color=never diff $PROFILES/system-1027-link $PROFILES/system-1028-link" ]]

# A boot followed by a failed switch can leave the new profile selected.
begin 6
select_generation 1029
printf 'error: builder for /nix/store/example.drv failed with exit code 2\n' >journal
finish exit-code 1
grep -Fq 'failed with exit code 2' "$INVOCATION_ID.body"
begin 7
finish signal TERM
grep -Fq 'signal TERM' "$INVOCATION_ID.body"
[[ $(wc -l <comparisons) == 2 ]]

# An incomplete attempt cannot confirm recovery of the failed activation.
printf -v INVOCATION_ID '%032x' 19
finish success 0
rm state/attempt
printf -v INVOCATION_ID '%032x' 20
finish success 0
begin 21
unlink "$PROFILES/system"
finish success 0
[[ $(wc -l <comparisons) == 2 ]]
select_generation 1029
begin 8
select_generation 1030
finish success 0
[[ $(tail -1 comparisons) == "--color=never diff $PROFILES/system-1028-link $PROFILES/system-1030-link" ]]

begin 9
select_generation 1031
finish exit-code 1
select_generation 1023
begin 10
select_generation 1032
finish success 0
[[ $(tail -1 comparisons) == "--color=never diff $PROFILES/system-1023-link $PROFILES/system-1032-link" ]]

begin 11
select_generation 1033
touch closure-only
finish success 0
[[ ! -e $INVOCATION_ID.body ]]

# A skipped pre-hook must not reuse a different invocation's snapshot.
printf -v INVOCATION_ID '%032x' 12
finish success 0
[[ $(wc -l <comparisons) == 5 && $(wc -l <posts) == 9 ]]
printf -v INVOCATION_ID '%032x' 13
printf 'error: token=not-for-the-feed <script>unsafe</script>\n' >journal
finish timeout ''
grep -Fq 'No safe error excerpt' "$INVOCATION_ID.body"
grep -Fq "journalctl _SYSTEMD_INVOCATION_ID=$INVOCATION_ID" "$INVOCATION_ID.body"
if grep -Eq 'token|unsafe|[<>&]' "$INVOCATION_ID.body"; then exit 1; fi

rm closure-only
begin 14
select_generation 1034
printf '[U*] #1 wezterm 1033 -> 1034\n' >rows
finish success 0
grep -Fxq 'Nightly updates:' "$INVOCATION_ID.body"
if grep -q 'Version changes:' "$INVOCATION_ID.body"; then exit 1; fi

begin 15
select_generation 1035
{
	printf '[U.] #1 sample 1 -> 2\n[U*] #2 wezterm 1034 -> 1035\n'
	printf 'Selection state changes:\n[C+] #1 optional 1\n'
	printf 'Added packages:\n[A+] #1 ripgrep 15.1.0\nRemoved packages:\n'
	printf '[R.] #%d removed-package 1\n' {1..1800}
} >rows
finish success 0
grep -Fq 'bytes omitted' "$INVOCATION_ID.body"
grep -Fq 'Version changes: 2 | Added packages: 1 | Removed packages: 1800' "$INVOCATION_ID.body"
grep -Fxq '[U.] #1 sample 1 -> 2' "$INVOCATION_ID.body"
grep -Fxq '[A+] #1 ripgrep 15.1.0' "$INVOCATION_ID.body"
if grep -Fq 'optional 1' "$INVOCATION_ID.body"; then exit 1; fi
grep -Fxq 'WezTerm: 1034 -> 1035' "$INVOCATION_ID.body"
grep -Fxq 'Closure size: 100 -> 101' "$INVOCATION_ID.body"

# Returning to a failed generation after a manual switch starts a new comparison.
rm rows
begin 16
select_generation 1036
finish exit-code 1
select_generation 1023
begin 17
finish exit-code 1
select_generation 1036
begin 18
select_generation 1037
finish success 0
[[ $(tail -1 comparisons) == "--color=never diff $PROFILES/system-1036-link $PROFILES/system-1037-link" ]]

command curl -qfsS --max-time 5 --unix-socket ntfy.sock 'http://localhost/nixos-changelog/json?poll=1&since=43200m' >events.json
