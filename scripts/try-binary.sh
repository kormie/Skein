#!/usr/bin/env bash
#
# Does what "Try it" in the README does, with a binary that `mix release skein` made:
# runs the refund agent, asks it for a refund, approves it and reads the trace. It also
# makes a project and runs its tests.
#
# The build workflow (.github/workflows/build.yml) runs this on the Linux binary, because
# a release can build without an error and still not start.
#
# Usage: bash scripts/try-binary.sh burrito_out/skein_linux
# Exit:  0 = it works, 1 = it does not. The output of the program is printed then.
set -euo pipefail

if [ $# -ne 1 ] || [ ! -x "$1" ]; then
  echo "Usage: bash scripts/try-binary.sh <binary>" >&2
  exit 1
fi

SKEIN="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
PORT="${PORT:-4137}"
SERVER=""

# The binary unpacks itself once for each version. Without a folder of its own, this
# would try the files that an older build of the same version left behind.
export SKEIN_INSTALL_DIR="$WORK/install"
mkdir -p "$SKEIN_INSTALL_DIR"

clean_up() {
  if [ -n "$SERVER" ]; then
    kill "$SERVER" 2>/dev/null || true
    wait "$SERVER" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap clean_up EXIT

fail() {
  echo "FAILED: $1" >&2
  if [ -f "$WORK/run.log" ]; then
    echo "--- the output of skein run" >&2
    head -c 6000 "$WORK/run.log" >&2
  fi
  exit 1
}

cd "$WORK"

echo "skein version"
"$SKEIN" version || fail "skein version"

echo "skein new, skein test"
"$SKEIN" new my_service > new.log || { cat new.log; fail "skein new"; }
(cd my_service && "$SKEIN" test) || fail "skein test in a new project"

echo "skein run"
cp "$ROOT/examples/refund_agent.skein" .
"$SKEIN" run refund_agent.skein --port "$PORT" > run.log 2>&1 &
SERVER=$!

ticket='{"id": "t-1", "details": "It arrived broken"}'
answer=""
for _ in $(seq 60); do
  kill -0 "$SERVER" 2>/dev/null || fail "skein run stopped"
  answer="$(curl -sS -X POST "localhost:$PORT/refunds" -d "$ticket" 2>/dev/null || true)"
  [ -n "$answer" ] && break
  sleep 1
done
echo "$answer"
id="$(sed -nE 's/.*"id":"([^"]+)".*/\1/p' <<< "$answer")"
[ -n "$id" ] || fail "POST /refunds did not answer with an id"

# The agent asks the model first, so it does not wait for a person at once.
approved=""
for _ in $(seq 20); do
  approved="$(curl -sS -o approve.json -w '%{http_code}' -X POST "localhost:$PORT/refunds/$id/approve")"
  [ "$approved" = 202 ] && break
  sleep 0.5
done
[ "$approved" = 202 ] || { cat approve.json >&2; fail "POST /refunds/$id/approve answered $approved"; }

echo "skein trace"
for _ in $(seq 20); do
  "$SKEIN" trace > trace.log 2>&1 || { cat trace.log >&2; fail "skein trace"; }
  grep -q "RefundAgent finished in Refund" trace.log && break
  sleep 0.5
done
cat trace.log
grep -q "RefundAgent finished in Refund" trace.log || fail "the trace does not show the refund"

echo "The binary works."
