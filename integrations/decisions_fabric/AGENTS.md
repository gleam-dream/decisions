# Decisions Fabric integration instructions

- This is a nested package in [decisions](../../AGENTS.md). Use the parent dev shell, design-gate pin and the parent's local `issues/` tracker; this package has no independent flake, gate copy or tracker.
- It turns what a finished Fabric agent run's model received into `decisions` reads, keeps their content as evidence, and builds the recommendation that names the run. It depends on the published cores by their Hex ranges (`decisions = ">= 0.7.0 and < 0.8.0"`, `fabric = ">= 0.10.0 and < 0.11.0"`), and its tests run against those releases; it is itself released by Git tag (`decisions_fabric-v<version>`), not on Hex. Neither core depends on the other or on this package.
- It uses only the public modules of both cores. When it needs something either core does not expose, report the gap; never import an `internal` module.
- The rules it applies are [ADR 0091](../../docs/adr/0091-a-fabric-runs-reads-are-derived-from-its-record.md#adr-0091): which actions are reads, how an argument is spelled, and when a run is contradicted. Change them there first.
- Test with real Fabric runs: an in-memory run store, a scripted model and the in-memory decisions store. No network and no PostgreSQL. `test/admit_example.gleam` holds the admitting job as compiled code (region `fabric-admit`), quoted by the root README.
- Run its checks from this directory in the parent shell:

```sh
nix develop ../.. --command bash -c 'gleam format --check src test && gleam build --warnings-as-errors && gleam test'
```

## Commit messages

Use a concise subject and an optional explanatory body. Do not add any commit
footers or trailers, including `Co-authored-by`, `Signed-off-by`, `Reviewed-by`,
`Acked-by`, or tool/AI attribution. Do not use `git commit --signoff` or let an
automated tool append a footer. Tracker-comment attribution rules apply only to
tracker comments, never to commit messages.
