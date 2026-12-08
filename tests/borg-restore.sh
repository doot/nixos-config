#!/usr/bin/env bash
set -euo pipefail

# Pass the script explicitly when the test and drill are separate Nix store files.
drill=$(realpath -- "${1:-$(dirname -- "$0")/../modules/borg/check-archive.sh}")
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
for var in "${!BORG_@}"; do unset "$var"; done
export BORG_REPO="$root/repo" BORG_BASE_DIR="$root/client" BORG_RSH=false
export HOME="$root/home" TMPDIR="$root/tmp" TZ=UTC
cd -- "$root"
grafana=var/lib/grafana/data/grafana.db
forgejo=var/lib/forgejo/data/forgejo.db
mkdir -p "$HOME" "$TMPDIR" "${grafana%/*}" "${forgejo%/*}"
borg init --encryption none ::

stamp() { date -u -d "$1" '+%Y-%m-%dT%H:%M:%S'; }
recent=$(stamp '2 hours ago')
sqlite3 -batch -bail "$grafana" 'CREATE TABLE org(id INTEGER PRIMARY KEY); INSERT INTO org VALUES (1);'
borg create --timestamp "$recent" "::borg-nmd-$recent" "$grafana"

output=$(bash "$drill" borg-nmd "$grafana" org)
[[ $output == *"borg-nmd-$recent"* ]] || {
	printf 'Healthy restore did not identify its archive\n' >&2
	exit 1
}
printf 'PASS Grafana: healthy archive\n'

# Spill the uncommitted deletion to the main file before copying the open transaction.
sqlite3 -batch -bail "$grafana" "
  PRAGMA journal_mode=DELETE; CREATE TABLE spill(x); PRAGMA cache_size=1;
  BEGIN; DELETE FROM org WHERE id=1; INSERT INTO spill VALUES (zeroblob(65536));
  SELECT writefile('hot.db', readfile('$grafana'));
  SELECT writefile('hot.db-journal', readfile('$grafana-journal'));
  ROLLBACK;" >/dev/null
[[ -s hot.db-journal && $(sqlite3 -readonly 'file:hot.db?immutable=1' 'SELECT count(*) FROM org') == 0 ]]
borg create --timestamp "$recent" "::hot-$recent" hot.db hot.db-journal
bash "$drill" hot hot.db org
printf 'PASS Grafana: hot journal restores the only committed org row\n'

# Keep the fixture writer open until the committed row and its WAL have been captured.
sqlite3 -batch -bail writer.db "
  PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;
  CREATE TABLE version (id INTEGER PRIMARY KEY, version INTEGER); PRAGMA wal_checkpoint(TRUNCATE);
  INSERT INTO version VALUES (1, 1);
  SELECT writefile('$forgejo', readfile('writer.db'));
  SELECT writefile('$forgejo-wal', readfile('writer.db-wal'));" >/dev/null
[[ -s $forgejo-wal && $(sqlite3 -readonly "file:$forgejo?immutable=1" 'SELECT count(*) FROM version') == 0 ]]
borg create --timestamp "$recent" "::borg-nsf-$recent" "$forgejo" "$forgejo-wal"
bash "$drill" borg-nsf "$forgejo" version
printf 'PASS Forgejo: committed row only in WAL\n'

reject() {
	local label=$1 expected=$2 log
	shift 2
	if log=$(bash "$drill" "$@" 2>&1); then
		printf 'FAIL %s: unexpected success: %s\n' "$label" "$log" >&2
		exit 1
	fi
	[[ $log == *"$expected"* ]] || {
		printf 'FAIL %s: %s\n' "$label" "$log" >&2
		exit 1
	}
	printf 'PASS %s\n' "$label"
}
# Super-journal record for the nonexistent fixture name "j" (length 1, checksum 0x6a).
printf '\x00\x04\x00\x01j\x00\x00\x00\x01\x00\x00\x00\x6a\xd9\xd5\x05\xf9\x20\xa1\x63\xd7' >>hot.db-journal
borg create --timestamp "$recent" "::multi-$recent" hot.db hot.db-journal
reject 'super-journal reference' 'unsupported super-journal' multi hot.db org

old=$(stamp '3 days ago')
borg create --timestamp "$old" "::old-$recent" "$grafana"
reject 'stale archive with a recent-looking name' 'outside the 48-hour window' old "$grafana" org
future=$(stamp '2 hours hence')
borg create --timestamp "$future" "::future-$recent" "$grafana"
reject 'future archive' 'outside the 48-hour window' future "$grafana" org

later=$(stamp '1 hour ago')
touch unrelated
for suffix in .failed .checkpoint .checkpoint.1; do
	borg create --timestamp "$later" "::borg-nmd-$later$suffix" unrelated
done
borg create --timestamp "$later" "::borg-nmd-other-$later" unrelated
output=$(bash "$drill" borg-nmd "$grafana" org)
[[ $output == *"borg-nmd-$recent,"* ]]
printf 'PASS ignored newer failed, checkpoint and foreign archives\n'
reject 'no matching completed archive' 'no completed archive' absent "$grafana" org

for job in borg-nmd borg-nsf; do
	if [[ $job == borg-nmd ]]; then
		db=$grafana
		table=org
	else
		db=$forgejo
		table=version
	fi
	borg create --timestamp "$later" "::$job-$later" unrelated
	reject "$job latest missing database (no fallback)" "$job-$later is missing $db" "$job" "$db" "$table"

	rm -f -- "$db" "$db-wal"
	sqlite3 -batch -bail "$db" "CREATE TABLE $table(id INTEGER PRIMARY KEY); INSERT INTO $table VALUES (1);
    CREATE TABLE other(x); INSERT INTO other VALUES (1);"
	# Damage an unrelated b-tree page: the application probe alone still succeeds.
	page=$(sqlite3 "$db" "SELECT rootpage FROM sqlite_schema WHERE name='other'")
	bytes=$(sqlite3 "$db" 'PRAGMA page_size')
	dd if=/dev/zero of="$db" bs="$bytes" count=1 seek="$((page - 1))" conv=notrunc status=none
	[[ $(sqlite3 -readonly "$db" "SELECT count(*) FROM $table") == 1 ]]
	last=$(stamp '30 minutes ago')
	borg create --timestamp "$last" "::$job-$last" "$db"
	reject "$job latest corrupt database" "$job-$last failed" "$job" "$db" "$table"
done

: >"$grafana"
borg create "::empty-$recent" "$grafana"
reject 'empty database file' 'contains an empty database' empty "$grafana" org
sqlite3 "$grafana" 'CREATE TABLE org(id INTEGER PRIMARY KEY);'
borg create "::norows-$recent" "$grafana"
reject 'empty application table' 'nonempty org table check' norows "$grafana" org
sqlite3 "$grafana" 'DROP TABLE org; CREATE VIEW org AS SELECT 1;'
borg create "::view-$recent" "$grafana"
reject 'view masquerading as application table' 'nonempty org table check' view "$grafana" org
ln -s unrelated "$grafana-journal"
borg create "::link-$recent" "$grafana" "$grafana-journal"
reject 'symlink journal' "invalid $grafana-journal" link "$grafana" org
reject 'malformed SQL identifier' 'invalid SQL identifier' link "$grafana" 'org;'
shopt -s nullglob dotglob
leftovers=("$TMPDIR"/*)
((${#leftovers[@]} == 0)) || {
	printf 'Leaked restore files in temporary directory\n' >&2
	exit 1
}
printf 'PASS cleanup after success and failure\n'
