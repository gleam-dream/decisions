// Control for build_a_bundle_point: a bundle declared with
// `decisions.bundle_point`.
import decisions

pub fn declare() {
  decisions.bundle_point("deploy.plan")
  |> decisions.editable([decisions.Adding])
}
