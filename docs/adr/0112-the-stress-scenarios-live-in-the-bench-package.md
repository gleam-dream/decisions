# The stress scenarios live in the bench package

<a id="adr-0112"></a>

Recorded on 2026-12-27. Moves the modules of [ADR-0026](0026-the-stress-scenarios-are-written-once-and-run-against-every-store.md#adr-0026). The scenarios are still written once and run against every store.

## Decision

- `decisions_otp/stress` and `decisions_otp/scale` are now `decisions_otp_bench/stress` and `decisions_otp_bench/scale`, in `integrations/decisions_otp/bench`. That package is not published.
- `gleam test` in `bench` runs the scenarios against the OTP store. `decisions_postgres` depends on `decisions_otp_bench` as a dev-dependency and runs them against PostgreSQL.
- `scripts/test.sh` runs the scenarios against both stores.

## Rationale and alternatives

- The two modules were more than half of the lines of `decisions_otp`, and no application imported them. The `bench` package already stated the rule that the library ships no benchmark.
- Publishing a third package for authors of other stores was rejected: none is known. They have `decisions/conformance` for the clauses one process can show, and can copy the scenarios from the repository.

## Consequences

- A store outside this repository can no longer run the scenarios from a published package.

## Verification

- `integrations/decisions_otp/bench/test/stress_test.gleam`, `every_scenario_is_run_test`; `integrations/decisions_postgres/test/decisions_postgres/stress_test.gleam`.
