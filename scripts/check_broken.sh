#!/usr/bin/env bash
# Breaks one rule at a time and checks that a test notices. Each patch under
# fixtures/broken/ breaks one rule of a job's life in a store or a runtime.
# Its first lines say which rule (`Rule:`), what runs (`Runs:`, `otp` for the
# tests of decisions_otp and its bench, or the name of a shared scenario, which runs against
# PostgreSQL), and what the failing output must hold (`Fails:`, one fragment a
# line). The run must fail with every fragment. Before that, everything that
# runs must pass without a patch.
#
# It runs on a copy of the working tree, never on the tree itself. It is no
# part of `scripts/test.sh`: run it after a change to
# `decisions_otp/backlog`, to a store that implements it, or to a scenario
# about it. A patch that no longer applies must be written again.
#
# Usage: nix develop --command bash scripts/check_broken.sh [patch name...]
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
patches="$root/fixtures/broken"
copy="$(mktemp -d "${TMPDIR:-/tmp}/decisions-broken.XXXXXX")"
trap 'rm -rf "$copy"' EXIT
(cd "$root" && tar -cf - --exclude=./.git --exclude=./.claude .) |
  tar -xf - -C "$copy"

run() {
  case "$1" in
  otp)
    local status=0
    (cd "$copy/integrations/decisions_otp" && gleam test) || status=1
    (cd "$copy/integrations/decisions_otp/bench" && gleam test) || status=1
    return "$status"
    ;;
  *) (cd "$copy" && bash scripts/test-postgres.sh stress "$1") ;;
  esac
}

field() {
  sed -n "/^diff /q; s/^$1: //p" "$2"
}

if [ $# -eq 0 ]; then
  for patch in "$patches"/*.patch; do
    set -- "$@" "$(basename "$patch" .patch)"
  done
fi

while IFS= read -r what; do
  if run "$what" >"$copy/output" 2>&1 </dev/null; then
    echo "PASS: unbroken, $what passes"
  else
    echo "FAIL: $what fails before any rule is broken" >&2
    tail -40 "$copy/output" >&2
    exit 1
  fi
done < <(for name in "$@"; do field Runs "$patches/$name.patch"; done | sort -u)

failed=0
for name in "$@"; do
  patch="$patches/$name.patch"
  (cd "$copy" && git apply "$patch")
  if run "$(field Runs "$patch")" >"$copy/output" 2>&1 </dev/null; then
    echo "FAIL: $name: nothing noticed" >&2
    failed=1
  else
    missing=0
    while IFS= read -r fragment; do
      if ! grep -qF -- "$fragment" "$copy/output"; then
        echo "FAIL: $name: the output does not hold: $fragment" >&2
        missing=1
      fi
    done < <(field Fails "$patch")
    if [ "$missing" -eq 1 ]; then
      failed=1
      grep -E 'FAILED|_test|^error' "$copy/output" | cut -c1-300 | head -20 >&2 || true
    else
      echo "PASS: $name is noticed"
    fi
  fi
  (cd "$copy" && git apply -R "$patch")
done
exit "$failed"
