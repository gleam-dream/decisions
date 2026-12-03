# Learning reads a bundle item by item

Status: in-progress
Category: enhancement

AI-assisted contribution.

Build ADR 0080 in the core: `learning.answer`, `learning.bundle_replay` and `BundleReplay`, with `bundle_tally` and `bundle_replay` sharing one scoring function; and the item supervision members of `decision-example.v1` (`item_policy_version`, `pre_judgments`, `items`, `item_reasons`, `hand_overs`, `returns`), each written only when the record holds some. Tests in `test/uc22_bundle_policies_test.gleam` and a compiled example in `examples/usage` (`bundle.replay`). Done when the full gate passes and the owner has reviewed the pull request.
