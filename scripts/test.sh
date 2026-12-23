#!/usr/bin/env bash
# Compiles and tests every package in the repository, in the Nix dev shell:
#
#   .                              the core package: build, gleam test
#   examples/usage                 build, gleam test, both on JavaScript too
#   integrations/decisions_otp     build, gleam test
#   integrations/decisions_otp/bench  build only: its run is a measurement
#   integrations/decisions_fabric  build, gleam test
#   integrations/decisions_postgres  build, scripts/test-postgres.sh
#   scripts/check_negative.sh      compiler-negative fixtures still fail
#
# Each package is built with --warnings-as-errors, and its Erlang sources
# under src/ and test/ are compiled with `erlc -Werror`. It does not run
# formatting or design-layer validation; CI runs those as separate steps.
#
# Usage: nix develop --command bash scripts/test.sh
set -euo pipefail
cd "$(dirname "$0")/.."

native_output="$(mktemp -d)"
trap 'rm -rf "$native_output"' EXIT

for package in . examples/usage integrations/decisions_otp integrations/decisions_otp/bench integrations/decisions_fabric integrations/decisions_postgres; do
  # Without its own manifest, gleam would build the root package here instead.
  if [[ ! -f "$package/gleam.toml" ]]; then
    echo "FAIL: missing $package/gleam.toml" >&2
    exit 1
  fi
  echo "== $package =="
  (
    cd "$package"
    gleam build --warnings-as-errors
    includes=()
    for directory in build/dev/erlang/*/include; do
      if [[ -d $directory ]]; then includes+=(-I "$directory"); fi
    done
    sources=()
    for directory in src test; do
      if [[ -d $directory ]]; then sources+=("$directory"); fi
    done
    if [[ ${#sources[@]} -gt 0 ]]; then
      ERL_LIBS="$PWD/build/dev/erlang" find "${sources[@]}" -name '*.erl' \
        -exec erlc -Werror ${includes[@]+"${includes[@]}"} -o "$native_output" {} +
    fi
    case "$package" in
    integrations/decisions_postgres | integrations/decisions_otp/bench) ;;
    *) gleam test ;;
    esac
    if [[ $package == examples/usage ]]; then
      # The core on the JavaScript target; without Node.js this fails.
      gleam build --target javascript --warnings-as-errors
      gleam test --target javascript
    fi
  )
  if [[ $package == integrations/decisions_postgres ]]; then
    bash scripts/test-postgres.sh
  fi
done

echo "== scripts/check_negative.sh =="
bash scripts/check_negative.sh

echo
echo "All packages and checks passed."
