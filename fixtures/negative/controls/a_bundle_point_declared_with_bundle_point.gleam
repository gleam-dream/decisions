// Control for a_bundle_point_declared_with_point.
import decisions
import decisions/bundle.{type Bundle}
import decisions/wire

pub fn declare(
  codec: wire.Codec(String),
) -> decisions.Point(Bundle(String), decisions.Bundled) {
  decisions.bundle_point("deploy.plan", of: codec)
}
