# Decisions usage examples

[![CI](https://github.com/gleam-dream/decisions/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gleam-dream/decisions/actions/workflows/ci.yml)
[![Gleam](https://img.shields.io/badge/Gleam-FFAFF3?logo=gleam&logoColor=000000)](https://gleam.run/)

Compiled, runnable examples of the public API, one module under
`src/decisions_usage/` per topic. The package depends on `decisions` by path
and imports only its public modules, so an incompatible change to the API fails
the build here. Each topic has a `run` function, and
`test/decisions_usage_test.gleam` asserts what it returns. The repository
[README](../../README.md) quotes the regions between `snips-start` and
`snips-end` markers.

Every topic runs over `decisions/memory`, the single-process store for tests
and examples.

## Run

From the repository root:

```sh
nix develop --command sh -c 'cd examples/usage && gleam test'
```

`scripts/test.sh` runs these tests as part of the full gate. After changing a
region, format the source and run `nix run .#snips -- --commands deny README.md`
from the repository root to update the README. See the
[design](../../docs/design/design-layer.pdf), "Verification gates", and
[ADR 0016](../../docs/adr/0016-usage-is-compiled-examples.md).
