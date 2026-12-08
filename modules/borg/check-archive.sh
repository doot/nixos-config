#!/usr/bin/env bash
set -euo pipefail
umask 077

die() {
	printf 'Borg archive check: %s\n' "$*" >&2
	exit 1
}
[[ $# == 1 || $# == 3 ]] || die 'usage: check-archive.sh ARCHIVE_PREFIX [RELATIVE_DB_PATH TABLE]'
prefix=$1
[[ $prefix =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]] || die 'invalid archive prefix'
: "${BORG_REPO:?set BORG_REPO to the backup job repository}"

# Match the NixOS job's complete timestamp before limiting by archive creation time.
pair='[0-9][0-9]'
glob="$prefix-$pair$pair-$pair-${pair}T$pair:$pair:$pair"
archives=$(TZ=UTC borg list --json --glob-archives "$glob" --sort-by timestamp --last 1 ::)
selected=$(jq -er '.archives[0] // empty | [.name, .start] | @tsv' <<<"$archives") || die "no completed archive for $prefix"
IFS=$'\t' read -r archive started <<<"$selected"
[[ -n $started ]] || die "$archive has no creation time"
created=$(TZ=UTC date --date="$started" +%s)
now=$(date +%s)
((created <= now && now - created <= 48 * 60 * 60)) || die "$archive is outside the 48-hour window"
printf 'Recent completed archive: %s (%s UTC)\n' "$archive" "$started"
[[ $# == 3 ]] || exit 0

path=$2 table=$3
[[ $path =~ ^([a-zA-Z0-9_-]+/)*[a-zA-Z0-9_-]+\.db$ ]] || die 'expected a relative database path'
[[ $table =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || die 'invalid SQL identifier'

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 1' HUP INT TERM
# WAL and rollback journals can carry persistent state; SQLite rebuilds the -shm index.
items=$(borg list --json-lines --format '{path}{type}{source}{size}{healthy}' "::$archive" \
	--pattern "+ pf:$path" --pattern "+ pf:$path-wal" --pattern "+ pf:$path-journal" --pattern '- **')
for suffix in '' -wal -journal; do
	size=$(jq -ers --arg p "$path$suffix" '
    map(select(.path == $p)) |
    if length == 0 then "absent"
    elif length == 1 and (.[0] | .type == "-" and .source == "" and .healthy) then .[0].size
    else error("not one healthy regular file") end' <<<"$items") || die "$archive has an invalid $path$suffix"
	if [[ $size == absent ]]; then
		[[ -n $suffix ]] || die "$archive is missing $path"
		continue
	fi
	borg extract --stdout "::$archive" "pf:$path$suffix" >"$work/db$suffix"
	[[ $(stat -c %s "$work/db$suffix") == "$size" ]] || die "$archive: short extract for $path$suffix"
done
[[ -s $work/db ]] || die "$archive contains an empty database"

mode=-readonly
if [[ -s $work/db-journal ]]; then
	# Refuse the super-journal trailer before recovery can follow its filename outside scratch.
	# readSuperJournal(): https://sqlite.org/src/file?name=src/pager.c&ci=version-3.54.0
	trailer=$(tail -c 8 -- "$work/db-journal" | od -An -tx1)
	[[ $trailer != *'d9 d5 05 f9 20 a1 63 d7' ]] || die "$archive: unsupported super-journal"
	mode=-ifexists # A hot journal requires write access to the extracted copy.
fi
result=$(SQLITE_TMPDIR="$work" sqlite3 -batch -bail -safe "$mode" -noinit -list -noheader "$work/db" "
  PRAGMA trusted_schema = OFF;
  PRAGMA query_only = ON;
  PRAGMA integrity_check;
  SELECT CASE WHEN EXISTS (SELECT 1 FROM main.sqlite_schema WHERE name='$table' AND type='table' AND rootpage>0)
    THEN EXISTS (SELECT 1 FROM main.\"$table\") ELSE 0 END;") || die "$archive failed SQLite validation"
[[ $result == $'ok\n1' ]] || die "$archive failed integrity or nonempty $table table check"
printf 'Verified SQLite restore: %s, table %s\n' "$archive" "$table"
