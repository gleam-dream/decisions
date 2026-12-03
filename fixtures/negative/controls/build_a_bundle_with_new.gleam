// Control for build_a_bundle.
import decisions/bundle
import decisions/vocabulary

pub fn sound() {
  let assert Ok(build) = vocabulary.item(name: "build")
  let assert Ok(smoke) = vocabulary.item(name: "smoke")
  bundle.new([#(build, "build"), #(smoke, "smoke")])
}
