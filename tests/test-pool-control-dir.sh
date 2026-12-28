#!/usr/bin/env bash
# ensure_pool_control_dir: <pool>/__control__ exists before the stack starts and
# is handed to the pool's own owner (repairing one a root sandbox-proxy made),
# with chown -h, and a planted symlink is refused, never followed.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SELF_DIR/helpers.sh"
# shellcheck source=/dev/null
source "$SELF_DIR/../install.sh"
set +e

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
CHOWN_LOG="$TMP/chown.log"
# Unprivileged runs cannot chown to another owner: record the call instead.
chown() { echo "$*" >> "$CHOWN_LOG"; }

pool="$TMP/pool"; mkdir -p "$pool"
owner="$(stat -c '%u:%g' "$pool")"

ensure_pool_control_dir "$pool"
assert_status 0 "$?" "fresh pool: succeeds"
assert_eq "yes" "$([[ -d "$pool/__control__" && ! -L "$pool/__control__" ]] && echo yes)" "fresh pool: __control__ is created as a real directory"
assert_eq "-h ${owner} ${pool}/__control__" "$(tail -n 1 "$CHOWN_LOG")" "fresh pool: handed to the pool owner with chown -h"

: > "$CHOWN_LOG"
ensure_pool_control_dir "$pool"
assert_eq "-h ${owner} ${pool}/__control__" "$(cat "$CHOWN_LOG")" "existing __control__ (e.g. root-owned): re-owned to the pool owner on every run"

link_pool="$TMP/link-pool"; mkdir -p "$link_pool" "$TMP/elsewhere"
ln -s "$TMP/elsewhere" "$link_pool/__control__"
: > "$CHOWN_LOG"
( ensure_pool_control_dir "$link_pool" ) 2>/dev/null
assert_status 1 "$?" "symlinked __control__: refused"
assert_eq "" "$(cat "$CHOWN_LOG")" "symlinked __control__: nothing chowned"

report_and_exit
