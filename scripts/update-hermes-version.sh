#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
rev=$(jq -er '.nodes[.nodes[.root].inputs["hermes-agent"]].locked.rev | select(test("^[0-9a-f]{40}$"))' flake.lock)
repo=$(mktemp -d)
trap 'rm -rf "$repo"' EXIT

# Counting merged commits needs the full history, but no trees or blobs.
git init --quiet --bare "$repo"
git -C "$repo" fetch --quiet --filter=tree:0 --no-tags https://github.com/NousResearch/hermes-agent.git \
	"$rev" 'refs/tags/v*:refs/tags/v*'

# Match hermes_cli.version_info: legacy calendar tags sort above stable releases.
tag=$(git -C "$repo" tag --merged "$rev" --sort=version:refname --list 'v[0-9]*' |
	jq -Rner '[inputs | select(test("^v(0|[1-9][0-9]{0,2})([.](0|[1-9][0-9]*)){2}$"))] | last // error("No reachable Hermes release")')
distance=$(git -C "$repo" rev-list --count "$tag..$rev")

jq -n --arg rev "$rev" --arg version "${tag#v}" --argjson distance "$distance" \
	'{rev: $rev, version: $version, distance: $distance}' >"$repo/version.json"
mv "$repo/version.json" systems/nix-slopfucker/hermes-version.json
