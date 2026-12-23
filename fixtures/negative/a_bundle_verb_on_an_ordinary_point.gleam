// Must not compile: a bundle verb on the desk of a point declared with
// `point`, even one whose output is a bundle. Such a point does not ask
// the policy again on a corrected list.
import decisions
import decisions/bundle.{type Bundle}
import decisions/memory.{type Tx}
import decisions_usage/bundle.{type Command} as _plan

pub fn unasked(
  desk: decisions.Desk(Bundle(Command), decisions.Ordinary, Tx),
  tx,
  card,
  judgment,
) {
  decisions.give(
    desk,
    in: fn(body) { body(tx) },
    lift: fn(refusal) { refusal },
    act: fn(_) { Ok(decisions.with_judgment(card, judgment)) },
  )
}
