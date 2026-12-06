// Must not compile: a state the application invents beside the three a
// key can be in. `Standing` is closed: open, recommended, or ended.
import decisions

pub fn describe(standing: decisions.Standing(o)) -> String {
  case standing {
    decisions.Open(_) -> "open"
    decisions.Recommended(_) -> "recommended"
    decisions.Ended(_) -> "ended"
    decisions.FinalButNotEnded(_) -> "final but not ended"
  }
}
