#!/usr/bin/env bash
# usage: check-speed.sh <list|search> <report.json> [limits.json]
# Fail when a benchmark number is past its limit in speed-limits.json
# (spec/11 "Speed limits"), or missing from the report. The list's are
# read from AppKit's cold run, the shipping list in a clean process.
set -euo pipefail

kind=$1 report=$2 limits=${3:-$(dirname "$0")/speed-limits.json}

case $kind in
  list) run='.runs[] | select(.implementation == "appkit" and .pass == "cold")' ;;
  search) run='.' ;;
  *) echo "check-speed.sh: unknown benchmark: $kind" >&2; exit 2 ;;
esac

measured=$(jq -s "[.[] | $run]"' | if length == 1 then .[0] else error("expected one run, found \(length)") end' "$report")
results=$(jq --argjson run "$measured" --arg kind "$kind" '
  .[$kind] | map(. as $entry | ($run | getpath($entry.path)) as $value
    | . + { value: $value, ok: (($value | type) == "number" and $value <= $entry.limit) })
' "$limits")

jq -r '.[] | "\(if .ok then "ok  " else "OVER" end)  \(.name): \(.value) (limit \(.limit))"' <<<"$results"
jq -r '.[] | select(.ok | not) | "::error::\(.name): \(.value), past the limit of \(.limit)"' <<<"$results"
jq -e 'length > 0 and all(.ok)' <<<"$results" >/dev/null
