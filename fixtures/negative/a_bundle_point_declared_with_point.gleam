// Must not compile: a bundle point declared with `point`. Only
// `bundle_point` declares one, so every bundle point asks the policy again
// on a corrected list.
import decisions
import decisions/bundle.{type Bundle}
import decisions/wire

pub fn forge(
  codec: wire.Codec(Bundle(String)),
) -> decisions.Point(Bundle(String), decisions.Bundled) {
  decisions.point("deploy.plan", codec)
}
