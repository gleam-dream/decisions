//// Reads built by hand in a test, where two contents for one read would
//// be a mistake in the test itself.

import decisions/vocabulary.{type Reads, type Ref}

/// `refs` as reads; the test stops when they give one read two contents.
pub fn reads(refs: List(Ref)) -> Reads {
  let assert Ok(reads) = vocabulary.reads(refs)
  reads
}
