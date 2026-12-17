#!/usr/bin/env bash
# Build the FK TCK runner and run it against the Elixir conformance shim.
#
#   scripts/tck.sh [SPEC_DIR] [REDIS_ADDR]
#
# SPEC_DIR  checkout of noizu-labs-fragmented-keys (default ../fragmented-keys)
# REDIS_ADDR optional host:port; adds the redis-backed run and interop against it
#
# Interop additionally needs FK_INTEROP_SHIM (a second shim command) and REDIS_ADDR.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
spec="${1:-$here/../fragmented-keys}"
redis="${2:-}"
runner=/tmp/fk-tck-ex
(cd "$spec/spec/tck/runner" && go build -o "$runner" .)
(cd "$here" && mix escript.build)
shim="$here/bin/fk-shim"
"$runner" run --shim "$shim" --cases "$spec/spec/tck/cases" --level metadata --profile all
if [ -n "$redis" ]; then
  "$runner" run --shim "$shim" --cases "$spec/spec/tck/cases" --level metadata --profile all --redis "$redis"
  if [ -n "${FK_INTEROP_SHIM:-}" ]; then
    "$runner" interop --shim-a "$shim" --shim-b "$FK_INTEROP_SHIM" --redis "$redis" \
      --cases "$spec/spec/tck/cases" --both-directions
  fi
fi
