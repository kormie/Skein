#!/usr/bin/env bash
#
# Checks that the version in mix.exs may be tagged and published:
#
#   1. mix.exs and apps/skein_cli/mix.exs have the same version.
#   2. CHANGELOG.md has a section `## v<version> (YYYY-MM-DD)`.
#
# The release workflow (.github/workflows/release.yml) runs this on every merge to
# main, before it looks for a new version. Run it yourself before you merge a pull
# request that changes the version.
#
# Usage: bash scripts/check-release.sh
# Exit:  0 = ready, 1 = problems, printed above.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

read_version() {
  grep -E '^[[:space:]]*version:[[:space:]]*"' "$1" | head -1 \
    | sed -E 's/.*version:[[:space:]]*"([^"]+)".*/\1/'
}

VERSION="$(read_version mix.exs || true)"
CLI_VERSION="$(read_version apps/skein_cli/mix.exs || true)"
fail=0

echo "Root mix.exs version:      ${VERSION:-<empty>}"
echo "skein_cli mix.exs version: ${CLI_VERSION:-<empty>}"

if [ -z "$VERSION" ]; then
  echo "ERROR: could not read a version from mix.exs"
  exit 1
fi

# 1. The two version sources must agree.
if [ "$VERSION" != "$CLI_VERSION" ]; then
  echo "ERROR: version mismatch — mix.exs=$VERSION, apps/skein_cli/mix.exs=$CLI_VERSION. Bump both to the same version."
  fail=1
fi

# 2. A dated CHANGELOG section is required.
ESC="$(printf '%s' "$VERSION" | sed 's/\./\\./g')"
if grep -qE "^## v${ESC} \([0-9]{4}-[0-9]{2}-[0-9]{2}\)" CHANGELOG.md; then
  echo "OK: dated CHANGELOG section for v$VERSION"
elif grep -qE "^## v${ESC}([^0-9.]|$)" CHANGELOG.md; then
  echo "ERROR: CHANGELOG.md has a '## v$VERSION' section but it is not dated. Use '## v$VERSION (YYYY-MM-DD)'."
  fail=1
else
  echo "ERROR: CHANGELOG.md has no '## v$VERSION (YYYY-MM-DD)' section. Add a dated entry."
  fail=1
fi

# Not a problem on main, where most merges leave the version alone.
if git ls-remote --exit-code --tags origin "refs/tags/v$VERSION" >/dev/null 2>&1; then
  echo "NOTE: tag v$VERSION already exists on origin, so a merge releases nothing. A release needs a new version."
fi

echo
if [ "$fail" -ne 0 ]; then
  echo "Release check FAILED for v$VERSION: fix the errors above."
  exit 1
fi
echo "Release check PASSED for v$VERSION."
