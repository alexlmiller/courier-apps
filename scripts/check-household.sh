#!/bin/bash
# Replay local Worker responses through Courier's shared inbox models.
set -euo pipefail
cd "$(dirname "$0")/.."
server=${1:-../courier-server}
scratch=$(python3 scripts/apple-storage.py swift)
tmp=$(mktemp -d)
trap 'rm -f "$tmp/report.json" "$tmp/wire.json"; rmdir "$tmp"' EXIT

(
  cd "$server"
  pnpm --silent test:household test/household-wire.test.ts --reporter=default --reporter=json --outputFile="$tmp/report.json"
)
node -e '
  const report = require(process.argv[1]);
  const captures = report.testResults.flatMap(t => t.assertionResults).map(t => t.meta?.courier).filter(Boolean);
  if (captures.length !== 1) throw Error("Expected one Courier household fixture");
  process.stdout.write(JSON.stringify(captures[0]));
' "$tmp/report.json" >"$tmp/wire.json"

export COURIER_HOUSEHOLD_WIRE="$tmp/wire.json"
swift test --scratch-path "${SCRATCH_PATH:-$scratch}" --filter HouseholdWireTests
