# shellcheck shell=bash

post() {
	curl --disable --silent --show-error --fail --max-time 10 --output /dev/null \
		-H 'Content-Type: text/plain; charset=utf-8' \
		-H "Title: $1: $CHANGELOG_HOST" -H "Tags: $2,nixos" \
		--data-binary @- -- "$CHANGELOG_URL" || echo 'Warning: failed to post to ntfy' >&2
}

select_diagnostic() {
	local match cause='' fallback=''
	while IFS= read -r match; do
		case ${match,,} in
		'failed with exit code '*) fallback=$match ;;
		*) cause=$match ;;
		esac
	done
	printf '%.120s' "${cause:-$fallback}"
}

current=$(readlink "$PROFILES/system" || true)
current=${current##*/}
if [[ ! $current =~ ^system-[0-9]+-link$ ]]; then current=''; fi

if [[ $1 == start ]]; then
	install -d -m 0700 "$REPORT_DIR"
	# A failed activation can leave the boot profile pointing at the failed generation.
	if [[ -n $current && -f $REPORT_DIR/failed ]]; then
		if read -r baseline failed <"$REPORT_DIR/failed" && [[ $current == "$failed" && -e $PROFILES/$baseline ]]; then
			current=$baseline
		else
			rm -f "$REPORT_DIR/failed"
		fi
	fi
	printf '%s %s %s\n' "$INVOCATION_ID" "$(date -u +%FT%TZ)" "$current" >"$REPORT_DIR/attempt"
	exit 0
fi

if [[ ! -f $REPORT_DIR/attempt ]] || ! read -r id started old <"$REPORT_DIR/attempt" || [[ $id != "$INVOCATION_ID" ]]; then
	started=$(date -u +%FT%TZ)
	old=''
fi

if [[ $SERVICE_RESULT != success ]]; then
	if [[ -n $old && -n $current && $old != "$current" ]]; then
		printf '%s %s\n' "$old" "$current" >"$REPORT_DIR/failed" || echo 'Cannot save upgrade baseline' >&2
	fi
	# Build logs can contain credentials. Only publish known diagnostic fragments.
	excerpt=$(
		journalctl --quiet --no-pager --lines=100 --output=cat "_SYSTEMD_INVOCATION_ID=$INVOCATION_ID" |
			LC_ALL=C grep -aioE \
				-e 'No space left on device|Read-only file system|Permission denied|Out of memory' \
				-e 'failed with exit code [0-9]{1,3}\b' \
				-e 'Could not resolve host|Connection (refused|timed out)|unable to download|HTTP error (403|404|500|502|503)' \
				-e 'hash mismatch|infinite recursion encountered|syntax error|undefined variable|Failed assertions|Failed to start' |
			select_diagnostic
	) || excerpt=''
	printf 'Upgrade attempt: %s (%s)\n%s\nCheck: journalctl _SYSTEMD_INVOCATION_ID=%s\n' \
		"$started" "$SERVICE_RESULT${EXIT_STATUS:+ $EXIT_STATUS}" "${excerpt:-No safe error excerpt available.}" "$INVOCATION_ID" |
		post 'NixOS upgrade failed' warning
	exit 0
fi

if [[ -z $old || -z $current ]]; then exit 0; fi
rm -f "$REPORT_DIR/failed"
if [[ $old == "$current" ]]; then exit 0; fi
body=$(
	nvd --color=never diff "$PROFILES/$old" "$PROFILES/$current" |
		python3 "$CHANGELOG" "$PROFILES/$old" "$PROFILES/$current" "$MESSAGE_LIMIT"
)
if [[ -n $body ]]; then
	printf '%s' "$body" | post 'NixOS update' package
fi
