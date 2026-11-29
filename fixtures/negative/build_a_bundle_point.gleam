// Must not compile: a bundle declared without `decisions.bundle_point`,
// which would skip the declaration's defaults and let its edits be chosen
// as a record.
import decisions
import gleam/option.{None}

pub fn forge() {
  decisions.BundlePoint(name: "deploy.plan", edits: [], validity: None)
}
