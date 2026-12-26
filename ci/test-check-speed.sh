#!/usr/bin/env bash
# Tests check-speed.sh against made-up reports.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# A report whose every number sits at `share` of its limit.
report() { # kind share
  jq --arg kind "$1" --argjson share "$2" '
    .[$kind] | reduce .[] as $entry ({}; setpath($entry.path; $entry.limit * $share))
    | if $kind == "list" then
        { runs: [. + { implementation: "appkit", pass: "cold" },
                 { implementation: "swiftui", pass: "cold" },
                 { implementation: "appkit", pass: "warm" }] }
      else . end
  ' "$here/speed-limits.json"
}

check() { "$here/check-speed.sh" "$1" "$work/report.json" >"$work/out" 2>&1; }

passes() { check "$1" || { echo "FAIL: $2"; cat "$work/out"; exit 1; }; }

fails() { # kind what expected-text
  if check "$1"; then echo "FAIL: $2"; cat "$work/out"; exit 1; fi
  grep -q "$3" "$work/out" || { echo "FAIL: $2: no '$3'"; cat "$work/out"; exit 1; }
}

for kind in list search; do
  report "$kind" 1 >"$work/report.json"
  passes "$kind" "$kind numbers at their limits pass"

  report "$kind" 1.01 >"$work/report.json"
  fails "$kind" "$kind numbers past their limits fail" "::error::"

  echo '{"runs": [{"implementation": "appkit", "pass": "cold"}]}' >"$work/report.json"
  fails "$kind" "a missing $kind number fails" "null"
done

report list 1 | jq '.runs[0].phases.wheel.cpuMilliseconds.p95 = 1000' >"$work/report.json"
fails list "one number past its limit fails" "scroll CPU per update, p95, ms: 1000"
test "$(grep -c '^OVER' "$work/out")" = 1 || { echo "FAIL: only that number is over"; exit 1; }

echo '{"runs": []}' >"$work/report.json"
fails list "a report without AppKit's cold run fails" "expected one run, found 0"

echo "check-speed.sh: all tests passed"
