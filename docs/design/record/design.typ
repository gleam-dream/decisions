#import "../.render/designlib.typ": *

#let title = [Record]
#let accent = "violet"
#let body = [
#section(title: "Foundation", lead: "The record context owns what a decision point is, how an occurrence moves, and what its record holds.", body: [
  #goal(title: "Every kind of recommender produces the same record")[A rule, a cascade, one model call, an agent loop and a person acting on their own authority each produce one recommendation of the same shape. They differ only in their explanation, so one point can climb from no model to a sampled model and back by publishing policy versions.]
  #goal(title: "A person sees what the model had")[The card shows the context the model started from and the reads it received, with their content as read and a mark on each input that has changed since. One reader function builds the model's typed context and the card's.]
  #no-goal(title: "A condition for proceeding inside the declaration")[A `Point` holds no rule for proceeding without a person. Every such rule is policy data, so a threshold has one home and changing it is a write.]
  #invariant(title: "Where an occurrence stands is a fold of its record", enforcement: "mechanism")[`occurrence.fold` and `occurrence.apply` compute the status from the entries alone. An entry that is illegal from the current status leaves the status unchanged.]
  #invariant(title: "Only the executor receives a released output", enforcement: "mechanism")[A guard receives the transaction and the subject; the release check receives a `ToRelease` value that no executor accepts; only the executor receives the opaque `Released` value, built for one release attempt inside the savepoint. The fixture `a_release_check_value_to_an_executor` fails to compile.]
  #invariant(title: "A verdict needs a recorded showing of the standing output", enforcement: "mechanism")[`decide` takes a card, which only `open` and `resume` construct. It refuses a card that names no recorded showing to its holder and a card shown before someone else corrected the output.]
  #invariant(title: "A policy reads only declared facts", enforcement: "mechanism")[The desk refuses to apply a policy that fails `publishable`. A policy written in Gleam with typed fact keys does not compile with a misspelt fact or a number rule on a text fact.]
  #invariant(title: "What is unknown never proceeds", enforcement: "mechanism")[A policy's default is an eligibility, so a policy proceeds only through a rule whose condition holds. `policy.evaluate` reads each condition as true, false or unknown and answers `Ask(otherwise)` at the first unknown one (#adr(59)).]
  #invariant(title: "A policy is well formed", enforcement: "mechanism")[`Policy` is opaque and `policy.new` refuses a count below one, a nested `Several`, an empty `Either`, a sample outside 0 to 100 and a hold of zero or less. The fixture `build_a_policy` fails to compile.]
  #invariant(title: "A bundle names each command once and is released once as a whole", enforcement: "mechanism")[`bundle.Bundle` is opaque: `bundle.new` and its codec refuse an empty list and an item name given twice, and `vocabulary.item` refuses an empty name, so no list is empty or names an item twice. A bundle is the output of one occurrence, so the one release (I1) hands the whole final list to the gated tool, and nothing of it runs before the verdict (#adr(77)). The fixture `build_a_bundle` fails to compile.]
  #invariant(title: "No item that needs a person is released without one", enforcement: "mechanism")[On a bundle whose desk reads an item policy, the fold accepts nothing while an item the item policy left to a person is unjudged, a proceeding answer asks the policy's default instead, and `decide_bundle`, the only verb that approves a waiting bundle, refuses an act that leaves such an item unjudged (`ItemUnjudged`); so every released item was judged by a person, by the item policy, or by a delegate point (#adr(78)).]
  #invariant(title: "Nobody passes a deny", enforcement: "mechanism")[A first answer `Deny` rejects the occurrence by the policy, and a verdict that would leave a list the policy denies is refused `PolicyDenies` and writes nothing; only a new policy version lifts a deny (#adr(78)).]
  #invariant(title: "A handed-over item is judged once, by its delegate", enforcement: "mechanism")[Nobody judges an item that is out on the bundle (`ItemHandedOver`); a card shown before a hand-over or a return is stale (`OutputChanged`); the bundle accepts one return per handed-over item from the point it went to and refuses any other (`NotHandedOver`); no release happens while an item is out, because the fold accepts nothing then, whether the policy's answer proceeds or asks for what the approvals already meet; and a bundle that settles first recalls its delegate, whose late return is refused (#adr(78)).]
  #invariant(title: "Only the bundle verbs judge a bundle", enforcement: "mechanism")[A `Point` and its `Desk` carry a kind in their type: `Ordinary` from `decisions.point`, `Bundled` from `decisions.bundle_point`, the only two functions that build a point; nothing changes a point's kind. `decide` and `review` take an ordinary desk, and `decide_bundle`, `reject_bundle`, `review_bundle` and `reject_reviewed_bundle` a bundled one. So no correction of a bundle is recorded without a reason per changed item, and no bundle verb runs at a point that would not ask the policy again (#adr(77)). The fixtures `decide_a_bundle_with_decide`, `review_a_bundle_with_review`, `a_bundle_verb_on_an_ordinary_point` and `a_bundle_point_declared_with_point` fail to compile.]
  #principle(title: "Keep everything on the record, including what failed")[A failed model attempt and a verdict whose release was refused and rolled back are each appended in a transaction of their own, so the record shows them although the transaction they happened in left nothing.]
  #principle(title: "Refuse with a type, never with text")[Every refusal is a variant of `decisions.Refusal`, every model failure has a cause that is a variant of `model.Cause`. A caller decides on a retry or a message from the variant.]
])

#pending-ledger(
  pending-entry(title: "Blind verdicts", kind: "build", since: "2026-11-15", adr: [#adr(15)])[
    A policy outcome that asks for a verdict formed before the recommendation is shown, and the verbs that give it: `AskBlind`, `open_blind`, `decide_blind` and `review_blind`. Agreement is then computed from the two outputs and the record says the verdict was blind. The types leave room: `Outcome`, `Eligible` and `Refusal` are documented as growing in a minor release.
  ],
  pending-entry(title: "Shadow recommendations", kind: "build", since: "2026-11-15", adr: [#adr(15)])[
    `shadow` records a second recommender's output on the same context, never acted on and tallied against the same verdicts, for a champion and a challenger.
  ],
  pending-entry(title: "Links between occurrences", kind: "build", since: "2026-11-15", adr: [#adr(15)])[
    A link on a proposal that names an earlier occurrence, so a reversal is a new occurrence at a reversal point and "what did this decision lead to" is answerable from records. Today `key` and `parent` are the only hooks.
  ],
  pending-entry(title: "Generic clients", kind: "build", since: "2026-11-15", adr: [#adr(15)])[
    A value that erases a point's output type behind closures, so that one queue, one MCP server or one page can hold cards of many points. The output's JSON Schema is already on the card document.
  ],
  pending-entry(title: "A consulted point that settles without an output", kind: "ruling", since: "2026-11-14", adr: [#adr(20)])[
    A consulted point that is rejected or expires never calls `inform`, so the consulting occurrence waits until its deadline, or forever without one. `inform` with no facts is accepted and lets the policy ask its default; nothing calls it automatically.
  ],
  pending-entry(title: "A delegate point whose desk returns nothing", kind: "ruling", since: "2026-12-01", adr: [#adr(78)])[
    A delegate desk wired without `returning` never calls `returned`, so a bundle that handed an item to it waits for that return until its own deadline, or forever without one, as a consulting occurrence does for an unwired consult. Nothing checks the wiring; the delegate's settlement notice is the application's hook.
  ],
  pending-entry(title: "One from finance and one from legal", kind: "ruling", since: "2026-11-14")[
    `Several(count, of)` counts different validators under one eligibility, and `Either` accepts when any one alternative is met. Requiring approvals from two different sets at once needs an `All` eligibility. The owner decided to add it when the first real point needs it; approvals already record the sets their validator held, so it is a small addition. Until then it is not built.
  ],
  pending-entry(title: "Moving an occurrence's deadline later", kind: "ruling", since: "2026-11-17", adr: [#adr(54)])[
    dash-crm may need a verb that moves an occurrence's deadline later, when a draft survives a newer customer message and the service window reopens. It would append an entry of its own to a record not begun or an undecided occurrence, carrying the whole new deadline computed when it is written (the point's validity is code and may change, so the fold cannot recompute it), and it would be refused once the record has lapsed by the store clock. It is built when dash-crm rules on concurrent drafts.
  ],
  pending-entry(title: "Admission order for points that only expect", kind: "ruling", since: "2026-11-16")[
    `happened` takes a lock per point and subject, so two `happened` calls about one subject run one after the other. A point whose triggers are admitted with `expect` alone, with no `happened`, has no such order between two expectations about one subject. Whether that matters is a question for the first application that needs it.
  ],
  pending-entry(title: "A policy condition cannot read who recommended", kind: "ruling", since: "2026-11-15")[
    A condition reads the recommender only through `OwnAct`. A rule such as "proceed when classifier v5 is sure" cannot name the recommender or its version; an application reports it as a signal instead.
  ],
  pending-entry(title: "A policy per tenant", kind: "ruling", since: "2026-11-14")[
    A tenant can be a declared fact that rules read today. Whether a tenant instead gets its own policy, read by the desk's policy function, is open.
  ],
  pending-entry(title: "Replaying a provider call under a changed prompt", kind: "ruling", since: "2026-11-14")[
    The record answers only the request that was made. A candidate with another prompt is unanswered (`NotRecorded`); scoring it needs a live call, which is no longer a replay.
  ],
  pending-entry(title: "A failed attempt has no identity", kind: "ruling", since: "2026-11-15")[
    `record_failure` records one attempt per call. Two attempts that failed alike look the same, so the desk cannot tell a second attempt from a repeated call. After an `Unavailable` outcome a caller reads the record (`NotRecommended(attempts)`) before calling again. Whether an attempt should carry an identity is open.
  ],
  pending-entry(title: "Codec evolution", kind: "ruling", since: "2026-11-14")[
    An entry that no longer decodes with its point's codec makes its record unreadable; the record is contained and set aside, not migrated. Entries carry no codec version.
  ],
  pending-entry(title: "The export's destination", kind: "ruling", since: "2026-11-14")[
    The `decision-example.v2` document exists. The lake it is appended to, its versioning and its pseudonymisation do not.
  ],
  pending-entry(title: "Whether hermeticity is enforced", kind: "ruling", since: "2026-11-14")[
    A model that performs its own I/O instead of reading through its sources is not stopped. The library hands out only the recorded path.
  ],
)

#section(title: "The model at a glance", lead: "A point declares; a desk binds it; an occurrence is the record the desk appends to.", visual: diagram(
  altitude: "L2", viewpoint: "domain-model", title: "The record's concepts and their cardinalities",
  nodes: (
    (id: "point", label: "Point", sub: "declaration", kind: "value-object", tint: "violet"),
    (id: "policy", label: "Policy", sub: "versioned data", kind: "value-object", tint: "violet"),
    (id: "desk", label: "Desk", sub: "point + tool + policy + port", kind: "component", tint: "violet"),
    (id: "occ", label: "Occurrence", sub: "folded from its record", kind: "aggregate", tint: "violet"),
    (id: "entry", label: "Entry", sub: "twenty kinds", kind: "event", tint: "violet"),
    (id: "card", label: "Card", sub: "one showing", kind: "value-object", tint: "violet"),
    (id: "tool", label: "Gated tool", sub: "guard + executor", kind: "component", tint: "violet"),
  ), edges: (
    (from: "desk", to: "point", relation: "dependency", label: "one point"),
    (from: "desk", to: "policy", relation: "call", label: "reads the current version"),
    (from: "desk", to: "tool", relation: "call", label: "releases to"),
    (from: "point", to: "occ", relation: "dependency", label: "one → many"),
    (from: "occ", to: "entry", relation: "dependency", label: "one → one or more"),
    (from: "occ", to: "card", relation: "dataflow", label: "shown as"),
  ), caption: [A desk holds no state and is built wherever it is needed. An occurrence's identity is its id; everything else about it is computed from its entries. The shape is recorded in #adr(1) and #adr(2).],
), body: [
  #entity(id: "point", title: "Point", description: [The declaration of a decision point. It is built once at wiring and stored nowhere but its name.], kind: "value-object", owner: "decisions", lifecycle: "immutable", domain: "record", tint: "violet")[
    #attribute(name: "Name", type: "Stable text", provenance: "authored")[Written on every occurrence's first entry. A desk refuses an occurrence of another point with `UnknownOccurrence`.]
    #attribute(name: "Output codec", type: "Codec of the output type", provenance: "authored")[The only translation between the output and stored text. Built from a json_blueprint codec it also carries the output's JSON Schema. A point is copied with every desk sent to a process or captured by a job, so a point's codec copies about as much as the json_blueprint codec it was built from (#adr(57)).]
    #attribute(name: "Kind", type: "Ordinary or bundled, a type parameter", provenance: "authored")[Fixed by the function that declares the point: `point` declares an ordinary one, `bundle_point` a bundled one. The desk has its point's kind, and the kind picks the verdict verbs that compile: `decide` and `review`, or the bundle verbs. Every other verb takes either kind.]
    #attribute(name: "Allowed verdicts", type: "Approve or reject, or approve, reject or correct", provenance: "authored")[Approve and reject by default. A correction on a point that allows none is `VerdictNotAllowed`.]
    #attribute(name: "Declared facts", type: "Facts of the output, signals and answers, each with its type and one source", provenance: "authored")[What a policy may read besides the recommender and the time waited. Each name has one source (#adr(60)).]
    #attribute(name: "Hold", type: "Optional duration", provenance: "authored")[A wait between every acceptance and its release (`with_hold`).]
    #attribute(name: "Hold in the policy", type: "Optional duration on `Proceed`", provenance: "authored")[A policy outcome `Proceed(sample:, hold:)` may carry its own hold, an undo window on what the policy accepted by itself. When it does, that hold is used; otherwise the point's `with_hold`. A new policy version changes the window for new acceptances, not for an occurrence already held (#adr(48)).]
    #attribute(name: "Withdrawers", type: "Optional decision set", provenance: "authored")[Holders of this set may withdraw a held occurrence besides its decider (`withdrawn_by`).]
    #attribute(name: "Validity", type: "Optional duration", provenance: "authored")[How long an occurrence may wait to be decided.]
    #attribute(name: "Superseding events", type: "Event names", provenance: "authored")[World events that expire an undecided occurrence about the same subject.]
    #attribute(name: "Reviewers", type: "Optional decision set", provenance: "authored")[Who may review a sampled occurrence.]
  ]
  #entity(id: "occurrence", title: "Occurrence", description: [One recommendation about one subject and everything that happened to it. The aggregate whose invariants every verb holds under the occurrence's lock.], kind: "aggregate", owner: "decisions desk", lifecycle: "stateful", domain: "record", tint: "violet")[
    #attribute(name: "Id", type: "Admission key or a new id", provenance: "derived")[With `recommend_once` the key is the id; keys are one namespace across every point of a store.]
    #attribute(name: "Entries", type: "Ordered entries numbered from 1", provenance: "observed")[The record. Failed attempts may come first; the recommendation follows them.]
    #attribute(name: "Trigger, subject, requester, parent, context", type: "Fixed by the recommendation entry", provenance: "derived")[Read from the first non-attempt entry.]
    #attribute(name: "Recommendation", type: "Output, recommender, explanation, signals, reads", provenance: "observed")[What the recommender proposed, never changed.]
    #attribute(name: "Deadline", type: "Optional time", provenance: "derived")[The effective deadline: the earliest of the recommendation's time plus the point's validity, the deadline the expectation carried, and the deadline the proposal carried. Fixed on the recommendation entry; a recommendation never moves it later (#adr(54)).]
    #attribute(name: "Informed facts", type: "Facts", provenance: "observed")[What consulted points returned.]
    #attribute(name: "Policy version and steps", type: "Version and the remaining timeline", provenance: "derived")[From the latest `policy_applied` entry.]
    #attribute(name: "Sampled", type: "Flag", provenance: "derived")[Set once any applied answer sampled it; it never clears.]
    #attribute(id: "status", name: "Status", type: "Status", provenance: "derived", state-type: "status", state-machine: "lifecycle")[Folded from the entries.]
    #relates(cardinality: "n : 1")[Belongs to one point.]
    #relates(cardinality: "1 : 0..n")[Has showings, verdicts, reviews, effect reports and assessments.]
  ]
])

#section(title: "Admission", lead: "A recommendation enters the record once per key, and the policy answers it in the same transaction.", body: [
  #points(
    [A recommender builds a proposal with `decisions.proposal(trigger:, about:, context:, recommending:)`, and adds `asked_by` when a person asked, `hanging_from` when the occurrence follows a run or another occurrence, and `valid_until(at:)` when the occurrence has a deadline of its own, an instant the application knows, such as the end of a service window. A recommendation by `Person(subject)` makes that person the requester without `asked_by`.],
    [`recommend` admits the proposal under a new id from the port. `recommend_once(key:)` admits it under `key` at most once: it loads the key, which locks it even though nothing exists yet, and returns the occurrence already there when one is, writing nothing. A key held by another point's occurrence is refused with `KeyTaken(point)`. Applications prefix keys with something the point owns.],
    [The recommendation entry fixes the effective deadline. When the occurrence's own deadline (its expectation's or its proposal's) has already passed by the store clock, the occurrence is recorded and expires at once as deadline passed: no policy runs and nothing is shown or released, and the verb returns the expired occurrence. On a lapsed record not begun whose expiry is not yet written, the expiry is written first and the recommendation after it, so a lapsed record has one shape whichever came first. The settlement notice is admitted by whichever write ended the record; a recommendation after an expiry admits none (#adr(54)). Otherwise the desk refuses with `InvalidFacts` a recommendation whose signals hold a fact the point does not declare with `signal`, or of another type (#adr(60)); it then reads the current policy through the desk's policy function, refuses with `NoPolicy` when it cannot be read and with `Unpublishable` when it reads an undeclared fact or compares a fact as the wrong type, evaluates it over the recommender and the facts, and records the answer with its version in a `policy_applied` entry.],
    [A model that failed before anything was recommended is recorded with `record_failure(key:, trigger:, about:, failure:)` in a transaction of its own. It appends an `attempt_failed` entry, writes a head with status `pending`, and returns every failed attempt so far. Each call records one attempt, so after an `Unavailable` outcome the caller reads the record before calling again. Once the key holds a recommendation it writes nothing. A later `recommend_once` on the key keeps the attempts at the start of the record; any other verb on such a key is refused with `NotRecommended(attempts)`, and `decisions.read_record` returns `NotBegun` for it. `record_failure_with(.., evidence:)` also points at evidence the application stored about the attempt, such as a provider exchange that did not decode; a model can name the same references in its failure's `evidence`, and `record_failure` stores them on the attempt after those. The reads the model received before it failed, which are its failure's `reads`, are stored on the attempt apart from its evidence (#adr(79)). The attempt, on the entry and on the folded record, holds the failure whole: one `model.Failure`. Give `record_failure` the key `recommend_once` will use for the same trigger, so attempts and recommendation share one record.],
    [`expect(desk, tx, key:, trigger:, about:)`, called in the transaction that receives a trigger, records that a recommendation is expected under the key: an `expected` entry, and a head with status `pending`. From then on `happened` for a newer event about the subject supersedes the record before it begins, and the `recommend_once` or `record_failure` that follows for the key is refused with `SupersededBefore(event)` and writes nothing. `expect` is safe to repeat; on a key that already holds a recommendation it does nothing (#adr(50)). An expectation made with `expect` has no deadline: a record that stays expected keeps status `pending` and its arrival time.],
    [`expect_until(.., valid_until:)` gives the expectation a deadline of its own, rounded down to whole milliseconds and written on the `expected` entry. The record not begun is then due at it: its head's due time is the deadline, and every write to the record compares `occurrence.pending_wake_times` before and after and schedules when they differ, so one wake-up is pending while it waits and none once it ended. A repeated expectation with an earlier deadline appends another `expected` entry and the earliest counts; one with an equal or later deadline, or none, writes nothing. On a key that already holds a recommendation it does nothing. At or after the deadline by the store clock the record is lapsed: the wake-up appends `expired` as deadline passed, its head's status becomes `expired`, it is settled and admits one settlement notice. An expectation whose deadline has already passed is written with its expiry at once. `expect`, `expect_until`, `record_failure`, `record_failure_with`, `read` and every verb that needs an occurrence are then refused with `DeadlinePassedBefore(deadline)` and write nothing; `read_record` returns `NotBegun`, with the cause in `ended`. A recommendation that follows is recorded and expires at once (#adr(54)).],
    [The subject lock: for an event the point declares, `happened` first loads `subject_lock(point:, subject:)` through the port, which locks that id for the rest of the transaction, and only then reads which records wait. Two `happened` calls about one subject of one point therefore run one after the other, and the second sees every record the first committed, including the key its transaction expected, so two triggers about one subject admitted at the same moment cannot both miss each other. The id is `subject_lock_prefix` (`decisions.subject-lock:`, reserved) followed by the lowercase hex SHA-256 of the point, the subject's kind and its id, 87 bytes in all; no entry is stored under it. A transaction that calls only `expect`, `recommend` or `recommend_once` takes no subject lock. Locks are taken in one order, the subject lock and then the records in `waiting`'s order, so a transaction that also expects a key calls `happened` before `expect`: the other order could deadlock with a later transaction and would supersede the key just expected. A key that was not expected first is still open to the superseding window.],
  )
  #behavior(title: "A trigger delivered again finds its occurrence", area: "Admission", level: "boundary")[
    #given[An occurrence was admitted under a key.]
    #when[The same trigger is delivered again, at once or later, with the same key.]
    #then[The existing occurrence is returned and nothing is written.]
    #then[Concurrent deliveries of one key admit one occurrence.]
  ]
])

#section(title: "Bundles", lead: "Several commands proposed together are one occurrence whose output is the ordered list; an item policy pre-judges each command, a person judges what it left to them or hands an item to a delegate point, and the bundle policy answers over the whole.", body: [
  #points(
    [A command is data: a value of the application's union type with its parameters, describing an action to run later. `decisions/bundle` holds `Bundle(o)`, an opaque ordered list of `#(Item, o)` in which no item name appears twice and which is never empty; `bundle.new(items)` refuses an empty list with `Empty` and a repeated name with `RepeatedItem(item)`. Abstaining is a command of its own, and a wrong approach is a rejection. The point's codec (`decisions.codec` of a bundle point) writes a JSON array of `{"item": name, "command": ...}` in order, each command exactly through the item codec, and refuses on decoding an empty list or an invalid or repeated name (#adr(77)).],
    [`decisions.bundle_point(name, of: codec)` declares a point of the kind `Bundled`, whose output is a `Bundle(o)` and which allows approve, reject and correct. A point's kind is in its type and its desk's, and only `bundle_point` declares a bundled one, so the bundle verbs take no other point and `decide` and `review`, which take an ordinary desk, take no bundle point. Everything else an occurrence has applies unchanged: cards and verdicts, deadlines, holds, one release, assessments and replay. Nothing runs while the list is judged; the release hands the approved list, as proposed or as modified, to the gated tool once.],
    [*Two levels of policy* (#adr(78)). The *item policy* (`decisions/item_policy.ItemPolicy`) is a versioned value of its own: rules over facts of one command, sharing `policy.Condition`, whose answers are `PreApprove`, `PreDeny(reason)`, `NeedsOperator` and `HandTo(point)`, and an answer when no rule holds. Item facts are declared with `decisions.item_fact(point, key, from:)` over one command, and the desk reads the current item policy through the reader `decisions.item_policy` wires, refusing one that reads an undeclared item fact or hands a command to an undeclared delegate point (`Unpublishable`; `item_publishable` checks it before publishing). A desk without an item policy pre-judges nothing, and its operator judges the whole list as before. A condition unknown on an item answers `NeedsOperator`. The *bundle policy* is the point's ordinary policy. It reads the application's list facts (`decisions.fact` over the bundle), computed over the list as it would be released, so a pre-denied item nobody kept is not in it, and seven number facts the library declares on every bundle point and counts from the record, item by item: `pending`, the items the item policy left to a person, or a delegate returned unjudged, that nobody judged since (an item still out is not pending); `pre_approved` and `pre_denied`, the items whose standing judgment is the item policy's, or a delegate point's own policy's when no person judged them there; `approved_by_person` and `denied_by_person`, the items a person judged, on the bundle or at a delegate point, kept or left out; `handed_over`, the items ever handed to a delegate point, returned or not, read from the recorded hand-overs so that an item which came back unjudged and an operator then judged stays counted; and `overridden`, the items a person judged against their pre-judgment: a pre-approved item they changed or removed, or a pre-denied one they kept, which is what `learning.policy_tally` counts as too permissive and too strict. A `decided` or `handed_over` entry keeps for each item judged whether it was kept, changed or removed, and an item one person changed stays changed when the next keeps it. `publishable` refuses an application fact of one of those names.],
    [At admission the item policy pre-judges every command and the `policy_applied` entry keeps each pre-judgment with the item policy's version beside the bundle policy's answer; nothing recomputes them later. Items pre-judged `HandTo` are handed over at once. Otherwise the bundle policy answers: a proceeding answer releases the list without a person, with pre-denied items left out; `Deny` rejects it; an asking answer puts it before the operators, each item marked pre-approved, pre-denied or needing them, on the card and in the card document's `items`.],
    [*No unjudged item proceeds.* While `pending` is above zero a proceeding answer asks the policy's default instead, as an unknown condition does (on a wake-up, the eligibility that stands), and the fold accepts nothing, whoever approved: so no verb releases an item the item policy left to a person before a person judged it. A list that would be empty because every item was denied is rejected, whatever the policy answers, with the reason category `every_item_denied`, since a bundle is never empty; the same holds when a delegate rejects the last item.],
    [*The operator's act.* `decisions.decide_bundle(desk, tx, card, judgment)` takes one `bundle.Judgment(o)`, started from the card with `decisions.judging(card)`. A judgment holds what the operator did, in order, and the showing it answers, and nothing about the bundle: the list shown, the items the item policy set aside and the items out with a delegate point are read from the record when it is given or previewed, so a judgment cannot invent them, and one started from another card is refused `OutputChanged`. `bundle.apply` shows what a judgment would do to a list its caller supplies, and its result cannot be given (the fixtures `build_a_judgment` and `give_an_applied_judgment` fail to compile). The acts are `keep`, `change` and `remove` an item, `add` one at a place, `move` one, and `hand_over(item, to: point)`, and the act approves the list it leaves (to reject the whole, use `reject_bundle`). Every item the item policy left to a person must be judged in it (`ItemUnjudged(item)`); a pre-judged item it does not name stands as pre-judged. Every corrected, removed or added item needs a reason, and so does every override of a pre-judgment, keeping a pre-denied item included (`ReasonMissing(item)`); a move alone needs none. It refuses too, writing nothing, a reason for an item in neither list (`UnknownItem(item)`), two reasons for one item (`ReasonGivenTwice(item)`), and an item reason with no category (`ReasonRequired`) or on missing context without a note (`NoteRequired`), all checked in the verdict path against the record loaded under the lock. An act that hands nothing over is a verdict: `Approve` when the final list equals the list shown, `Correct(final, Reason(decisions.revised, None))` otherwise, with all the checks and refusals of `decide`; the whole correction has no reason of its own, because each change has an item reason, and `decisions.revised` names its category. An act that hands an item over is a `handed_over` entry, not a verdict. `decisions.preview(desk, tx, card, judgment)` takes the lock and reads the clock as the verb does, runs every check `decide_bundle` runs and asks the policy as it would, in the caller's transaction, and writes nothing: it says the list would be released, would wait for whom, or would wait for the items out, or returns the refusal submitting would earn, such as `ItemUnjudged` naming an item still to judge or `PolicyDenies`. Nothing is recorded before the submit. `bundle.whole(judgment, final:, reasons:)` judges every item at once, for an interface that edits the whole list; it leaves the items out with a delegate point unjudged, and refuses `ItemHandedOver` a `final` that changes one. A judgment that, applied to the list shown, names an item the list does not hold, adds one it holds, or both hands an item over and judges it is refused `BadJudgment`, one that removes every item `NothingLeft`, and one that names an item out with a delegate point `ItemHandedOver`. `reject_bundle(desk, tx, card, reason:, reasons:)` rejects outright with optional item reasons naming items of the list shown; `review_bundle(desk, tx, card, final:, reasons:)` is the review counterpart of ADR 0077's verdict, with its reason rules, judging the list as it stood at the reviewer's showing: `occurrence.reviewed`, the standing list replaced by each earlier review's correction in order, which is also what the card shows and what the tally reads as the final list. A showing made before someone else's correction, a verdict's or a review's, is refused `OutputChanged`. `reject_reviewed_bundle(desk, tx, card, reason:, reasons:)` rejects a released list on review, under the reason rules of `reject_bundle`. These four are the only verdicts a bundle point's desk accepts: a plain `decide` or `review` on it does not compile, so no correction of a bundle lacks its item reasons and no act leaves an item that needs a person unjudged. Whether a bundle was pre-judged is read from the record: its first `policy_applied` entry keeps an item policy version.],
    [*`Deny` is absolute.* An act that would leave a list the bundle policy denies is refused `PolicyDenies(reason)` and writes nothing; `record_refusal` keeps it as a `verdict_refused` entry. Only a new policy version lifts a deny.],
    [*The re-ask.* A bundle point asks the policy again when an act changes the standing list or its judgments, in that act, and after the last handed-over item returned, at the wake-up the return made due: the desk applies the policy to the facts of the list as it now stands (its output facts recomputed and the judgment counts) and appends the answer as a `policy_applied` entry. Once a person's act changed the list (a correction, or a hand-over act or a delegate's return that left another list), the recommendation's signals and the answers consulted points gave before describe the list that was replaced, so they are dropped: a rule that reads one finds it unknown and the policy's default is asked. While the list stands as recommended, with or without the items the item policy pre-denied, the signals and the answers are read. An immediate consult asks the default instead and keeps the later steps, a later consult step sends the consulted point the standing list, without the signals once the list was changed, and the policy read on its answer reads the output facts of the standing list and the answers informed since the last change. A proceeding answer's hold applies in place of the point's. The fold then decides: a proceeding answer accepts; an asking answer accepts only when the approvals of the corrected list, the corrector's first, meet its eligibility; otherwise the occurrence waits for whoever the new eligibility admits. A `policy_applied` entry folds on an accepted occurrence only here, because every other verb holds or releases an acceptance in the verb that reached it. The same verdict with the same judgment on the same card, resumed or not, stands and writes nothing (the verdict is computed from the list standing at the card's showing, and recognised by the checks as they ran on that showing), a card shown before someone else's correction, hand-over or review correction, or a delegate's return, is refused `OutputChanged` whatever the occurrence has become since, so the same act sent again after a return is refused too, and `Several` counts approvals of the corrected list afresh.],
    [*Hand-over* follows the consult pattern (#adr(78)). A bundle point declares its delegate points with `decisions.hands_to(point, name)`, and an item goes to no other: an item policy that answers `HandTo` an undeclared point is not publishable (`item_publishable`, `UndeclaredDelegate`), and a judgment that hands an item to one is refused `BadJudgment(NotADelegate)`, so a point nobody wired is found when the policy is published and not at every admission. In the transaction of the act, or of the admission for `HandTo`, the bundle desk's `handing_over` handler receives an opaque `HandOver` and passes it to `decisions.take` on the desk of the point it names (`hand_over_point`). The library, not the application, recommends the delegate occurrence: an ordinary occurrence whose id is the hand-over's key, which names the bundle, the item and how many times it was handed over (so an item handed over again after an unjudged return gets a delegate occurrence of its own), whose output is the one command, whose recommender, explanation and reads are the bundle recommendation's whole, since they are what the model received when it proposed the item (#adr(79)), with no signals, whose parent is the bundle (`ParentBundle`), and whose context is the bundle recommendation's manifest whole, since the context is the decision's, plus a reference to the bundle's record at its recommendation, which holds the commands as the model recommended them and none of the operators' judgments, so the delegate's card can show them read-only. The library enforces only what it hands over, the reference to that record as recommended; the application's renderer shows that record and nothing later on the bundle. The whole context reaches the delegate, so the delegate point's eligibility should admit only people allowed to read it. The delegate judges with the ordinary verbs under the delegate point's own policy, eligibility and deadline; its release is the return to the bundle, so the library runs no guard, release check or tool for a delegate occurrence and records the release under the tool name `decisions.return_tool`: the command reaches a gated tool once, with the bundle's list, whatever tool the delegate desk drives for the occurrences recommended at it directly. Because the id is always the key, a recall always finds the delegate, and a hand-over taken again finds the occurrence it made and writes nothing; `take` refuses a desk of another point (`HandOverFailed`) and a key that holds any other occurrence (`KeyTaken`). What makes an occurrence a delegate is its parent, `vocabulary.ParentBundle(bundle)`, and nothing else: only `take` records it, `recommend` and `recommend_once` refuse a proposal that hangs from one (`ReservedParent`), and no record written before hand-overs existed holds it. So an occurrence an application recommended is never released without its tool, whatever its trigger kind and whatever occurrence it hangs from; the trigger kind `hand_over` that `take` writes only names the trigger. A delegate point's own policy may approve without a person: that approval counts as automated, not as a person's judgment. While an item is out, the bundle still waits for whoever the bundle policy asked: the operators open it, the card shows each item that is out as with its delegate point, and their act judges every other item; judging an item that is out is refused `ItemHandedOver(item)`. Once their act is recorded, the bundle waits for the returns (the status `WaitingForReturns`, which a store's head keeps as `recommended`), and `open` refuses it `NotAwaiting`.],
    [*The return.* When the delegate occurrence settles, the delegate desk's `returning` handler runs in the same transaction and the application calls `decisions.returned` on the bundle desk with the `Return` the library built from the delegate's record (opaque, so no return can be forged; `decisions.return_of` reads one from a settled delegate). The return carries the delegate key the bundle gave when it handed the item over, and the bundle accepts it only for the item now out at that point whose key that is. The key is built from the bundle, the item (a slash in its name escaped, so no two bundles share a key) and the count of its hand-overs, and it is compared, never parsed, so an item whose name holds a slash returns like any other. A key is an occurrence id and a store bounds an id, so a key that would pass 255 bytes, for a long bundle key or item name, is `hand-over:` and the SHA-256 of that readable form instead: bounded, and never equal to a readable key, which always holds a slash. `take`, the return and the recall compute the one key; `returned` appends one `returned` entry: a release returns the item approved (kept) or corrected (replaced), a rejection removes it, each with the delegate's reason, and an expiry, a withdrawal or a refusal returns it unjudged with that cause, needing a person again. A return for an item not out with that point, for an earlier hand-over of it, or returned already, is refused `NotHandedOver`; the delegate's own verb treats that refusal as a moot return and settles anyway. `returned` only records: it reads no policy and releases nothing, so a bundle policy that cannot be read or published, or a bundle tool that refuses, never fails the delegate's verdict. The last return makes the bundle due at once (`occurrence.returned_at`, among its wake-up times), and until its wake-up nobody is asked: a bundle the operators had not yet judged stops waiting for them, since no approval given before a return counts after it. That wake-up asks the policy again on the list as it stands and acts on the answer as any wake-up does: a proceeding answer accepts the list, which is held under the point's hold or released there, an asking answer waits for that set with `Several` counting afresh, and a list whose every item the delegates rejected is rejected. A wake-up that cannot read the policy fails and is delivered again. A bundle that waits for a consulted point is not made due: that point's answer asks the policy, and it too rejects a list whose every item the delegates rejected, whatever the policy answers. A return to a bundle whose deadline passed is recorded, and the bundle's wake-up expires it. A deny at that wake-up can refuse nobody's act, so it is recorded as the deny it is, with the policy's default set it sends the bundle to (`deny_asks` on the `policy_applied` entry) and no later steps, and that set's acts on the list a deny refuses until they change or reject it: while that deny is the policy's latest answer (`occurrence.sent_back_to`), every act asks the policy again, an approval of the unchanged list on a bundle with no item policy included. When a bundle with an open hand-over is rejected, expires or is superseded, its `recall` handler runs in the same transaction with the library's `Recall`, and the application passes it to `decisions.recall` on the delegate desk, which expires the delegate occurrence with the cause `Recalled` (a delegate never created, or settled already, is left alone, and so is an occurrence under the delegate's key that does not hang from this bundle, such as one of the application's own when the bundle was denied before its hand-over was taken; so is a key the desk holds no occurrence of, which a recall wired to the wrong desk would leave unrecalled, its later return refused as moot); a recalled delegate returns nothing. The handlers fail with `HandlerFailure`, so a nested verb's refusal keeps its disposition. A return locks the delegate, then the bundle; a recall locks the bundle, then the delegate: a return and a recall that meet, each holding its first lock, end with one of them as contention, nothing of it written, and the store's `Contended` is retried and finds the other's result (#adr(78)).],
    [Item reasons are kept on the `decided`, `handed_over` and `reviewed` entries as `reasons`, item to reason, written only when there are some, and read back through `vocabulary.item`, so an entry whose reason names no item does not decode. `occurrence.item_reasons` returns every one of them as `ItemReason(by, item, reason)`, in record order, with the delegates' reasons from `returned` entries (by the delegate, or by the delegate point when its policy judged), so the reasons of every person who judged an item stay visible.],
    [`bundle.diff(recommended, final)` matches items by name, so a rename reads as removed and added, and a reused name as kept when its command is the same and corrected when it differs: `Kept(command, moved:)`, `Corrected(from, to, moved:)`, `Removed(command)` or `Added(command)`, in the final list's order and then the removed items in the recommended order. `moved` is true for a kept or corrected item outside the longest common subsequence of the names both lists hold; of equally long ones, the one that keeps the earliest recommended items.],
    [*Measurement.* `learning.bundle_tally` counts per recommender proposals approved as proposed, approved as modified and rejected outright, apart from them the accepted lists no person judged (`unchecked`: no verdict, no review and no item a person judged, on the bundle or at a delegate point), which say nothing about whether the list was right as proposed (#adr(80)), and in accepted proposals the items proposed, kept, corrected, removed, added and moved, and apart from them the items *unverified*: kept or left out with no person ever judging them, because the item policy or a delegate point's policy judged them or the policy released the list. The final list is the standing output changed by each review in order (`occurrence.reviewed`), so a review's correction or rejection reaches the tally and a sampled review turns the unverified items it judges into judged ones. `bundle_precision` is the share of person-judged proposed items kept unchanged; `bundle_recall` the share of final person-judged items whose slot the recommender proposed (kept or corrected). Waiting, expired and withdrawn proposals count only as proposed. `learning.policy_tally` counts per item-policy version the pre-judgments a person upheld and overrode, as too permissive (pre-approved, then changed or removed) and too strict (pre-denied, then kept), and `learning.deny_tally` counts per bundle-policy version, from the version each entry records, the proposals a deny rejected, the acts it refused, and the bundles it sent back after a return; a rejection because every item was denied is not counted there. A proposal the policy denied counts in the bundle tally's `denied`, not as rejected outright. `learning.escalations` counts per delegate point the items handed over and how they returned (approved, corrected, rejected or unjudged), the items still out, and those recalled when their bundle settled first.],
  )
  #behavior(title: "One operator's changes are one correction, released once", area: "Bundles", level: "boundary")[
    #given[A bundle point with no hold whose policy asks the operators for every list, and an occurrence recommending migrate, build and deploy, waiting for one operator's verdict.]
    #when[The operator corrects build, removes deploy, adds smoke after build, with a reason for each, and approves with `decide_bundle`.]
    #then[The record holds one `decided` entry correcting the output to migrate, build corrected, smoke, with three item reasons, a `policy_applied` entry asking the operators again, which the corrector's own approval meets, and one `released` entry.]
    #then[The gated tool receives that list once, and the diff reads migrate kept, build corrected, smoke added, deploy removed.]
  ]
  #behavior(title: "An added command the policy sends elsewhere waits", area: "Bundles", level: "boundary")[
    #given[A bundle point whose policy asks finance for any invoice of 1000 or more and the operators otherwise, and an occurrence recommending one reply, waiting for the operators.]
    #when[An operator who holds no finance set adds an invoice of 50 000 with a reason and approves with `decide_bundle`.]
    #then[The record holds the `decided` correction and a `policy_applied` entry asking finance; nothing is released.]
    #then[A finance holder's approval of the corrected list releases it once.]
  ]
  #behavior(title: "A change without a reason is refused", area: "Bundles", level: "boundary")[
    #given[A bundle point's occurrence recommending three commands.]
    #when[The operator removes a command and gives no reason for it.]
    #then[`decide_bundle` refuses with `ReasonMissing` and writes nothing.]
  ]
  #behavior(title: "Approving the last item that needs a person releases the bundle", area: "Bundles", level: "boundary")[
    #given[A bundle point whose item policy pre-approves replies and leaves everything else to a person, and whose bundle policy proceeds when `pending` is 0 and the total is under 2000 and otherwise asks the operators; an occurrence recommending a reply and an invoice of 400, waiting for the operators.]
    #when[An operator keeps the invoice and approves with `decide_bundle`.]
    #then[The record holds one `decided` approval and a `policy_applied` entry that proceeds; the gated tool receives the list once.]
    #then[`preview` with the same judgment said "release" before the submit, and with no judgment of the invoice it named the invoice as unjudged.]
  ]
  #behavior(title: "A routine bundle runs with no person", area: "Bundles", level: "boundary")[
    #given[The same point, and a recommendation whose every item the item policy pre-approves.]
    #when[It is recommended.]
    #then[The `policy_applied` entry holds every item's pre-judgment and the item policy's version, the list is released once, and the tally counts every item unverified.]
  ]
  #behavior(title: "An item that needs a person is never waved through", area: "Bundles", level: "boundary")[
    #given[A bundle waiting for the operators with one item marked as needing them.]
    #when[An operator approves without judging that item.]
    #then[`decide_bundle` refuses with `ItemUnjudged` and writes nothing.]
  ]
  #behavior(title: "Keeping a pre-denied item needs a reason", area: "Bundles", level: "boundary")[
    #given[A bundle in which the item policy pre-denied a refund.]
    #when[An operator keeps the refund with no reason.]
    #then[`decide_bundle` refuses with `ReasonMissing` for the refund; with a reason it stands, and the policy tally counts the pre-denial as too strict.]
  ]
  #behavior(title: "A list the policy denies is never released", area: "Bundles", level: "boundary")[
    #given[A bundle policy that denies any list holding both an invoice and a refund, and an occurrence recommending a reply and an invoice, waiting for the operators.]
    #when[An operator adds a refund with a reason and approves.]
    #then[`decide_bundle` refuses with `PolicyDenies` and writes nothing; `record_refusal` keeps the attempt as a `verdict_refused` entry.]
    #then[A recommendation the policy denies at admission is rejected by the policy, with no card.]
  ]
  #behavior(title: "A handed-over item is judged alone and returns to the bundle", area: "Bundles", level: "boundary")[
    #given[An occurrence recommending a reply, an invoice of 1200 and a follow-up, waiting for the operators.]
    #when[An operator keeps the follow-up and hands the invoice to `invoice-review`, and a finance holder corrects the invoice to 1150 with a reason.]
    #then[In the delegate's transaction the bundle's record gains a `returned` entry with the corrected invoice and the delegate's reason, and nothing else: no policy is read and nothing is released.]
    #then[The bundle's next wake-up, due at once, appends a `policy_applied` entry that proceeds and one `released` entry; the gated tool receives the reply, the invoice of 1150 and the follow-up once.]
    #then[The delegate's card showed the invoice, the bundle recommendation's context and the other commands as recommended, and not the operator's judgments.]
  ]
  #behavior(title: "The operator judges the rest while an item is out", area: "Bundles", level: "boundary")[
    #given[A bundle whose item policy handed the invoice to `invoice-review` at admission, and whose bundle policy asked the operators.]
    #when[An operator opens it before finance acts.]
    #then[The card shows the invoice as with `invoice-review`; the operator's act judges the other items, and a judgment of the invoice is refused `ItemHandedOver`.]
    #then[After the operator's act nobody can open the bundle until the invoice returns; then the policy is asked again, and if it asks the operators, they judge the list again.]
  ]
  #behavior(title: "A list judged unchanged is an approval", area: "Bundles", level: "boundary")[
    #given[A bundle point with no hold, and its occurrence waiting for one operator's verdict, its list as recommended.]
    #when[The operator gives `decide_bundle` a judgment that changes nothing, or the list the card showed through `bundle.whole`.]
    #then[The verdict is `Approve`; it meets the eligibility, so the list is released as proposed, and the tally counts the proposal as approved as proposed.]
  ]
  #behavior(title: "A hand-over nobody judged comes back to the operators", area: "Bundles", level: "boundary")[
    #given[A bundle whose invoice was handed to a delegate point whose occurrences are valid for a day.]
    #when[The delegate occurrence expires.]
    #then[The bundle's record holds a `returned` entry, unjudged by expiry, and the bundle waits for the operators with the invoice needing them again.]
    #then[If the bundle expires first, the delegate occurrence is expired as recalled and a later return is refused `NotHandedOver`.]
  ]
  #behavior(title: "A list rejected outright releases nothing", area: "Bundles", level: "boundary")[
    #given[A bundle point's occurrence whose list the operator finds wrong in approach.]
    #when[The operator rejects it with `reject_bundle`.]
    #then[Nothing is released, and the tally counts the proposal as rejected and none of its items.]
  ]
])

#section(title: "The lifecycle", lead: "Ten statuses, twenty entry kinds, and one fold that applies them.", body: [
  #state-type(id: "status", title: "Status", variants: (
    (id: "recommended", description: [Recorded and waiting for the policy, or for a consulted point when the status names one.]),
    (id: "awaiting", description: [Waiting for verdicts from whoever an eligibility admits.]),
    (id: "waiting_for_returns", description: [On a bundle point, waiting for the return of each item handed to a delegate point, and once the last has returned for the wake-up that asks the policy again. Nobody is asked meanwhile. A store's head keeps it as `recommended` (#adr(78)).]),
    (id: "accepted", description: [Accepted and not yet held or released. No verb ends here.]),
    (id: "held", description: [Accepted and waiting until the hold ends before release.]),
    (id: "released", description: [The final output reached its gated tool under the release key. Settled.]),
    (id: "rejected", description: [A validator rejected it with a reason, or the policy denied it. Settled.]),
    (id: "expired", description: [Its deadline passed or an event superseded it. Settled.]),
    (id: "withdrawn", description: [The decider took the held output back. Settled.]),
    (id: "refused", description: [The guard or the gated tool refused a release nobody waited on. Settled.]),
  ))
  #state-machine(id: "lifecycle", subject: "occurrence", state-field: "status", state-type: "status", title: "The occurrence lifecycle", flow: "top-to-bottom", initial: "recommended", accepting: ("released", "rejected", "expired", "withdrawn", "refused"), states: ("recommended", "awaiting", "waiting_for_returns", "accepted", "held", "released", "rejected", "expired", "withdrawn", "refused"), transitions: (
    ("recommended", "accepted", "policy proceeds"),
    ("recommended", "awaiting", "policy asks"),
    ("recommended", "recommended", "policy consults / answer informs / item returns while consulting"),
    ("recommended", "waiting_for_returns", "policy proceeds with an item out"),
    ("awaiting", "waiting_for_returns", "item handed over / act with an item out / last item returns"),
    ("waiting_for_returns", "waiting_for_returns", "item returns"),
    ("waiting_for_returns", "accepted", "wake-up: policy proceeds"),
    ("waiting_for_returns", "awaiting", "wake-up: policy asks or denies"),
    ("waiting_for_returns", "rejected", "wake-up: every item rejected"),
    ("waiting_for_returns", "expired", "deadline / superseded"),
    ("recommended", "rejected", "policy denies"),
    ("awaiting", "rejected", "step denies"),
    ("recommended", "expired", "deadline / superseded"),
    ("awaiting", "awaiting", "approval short of the count / step asks"),
    ("awaiting", "accepted", "enough approvals / step proceeds"),
    ("awaiting", "recommended", "step consults"),
    ("awaiting", "rejected", "reject"),
    ("awaiting", "expired", "deadline / superseded"),
    ("accepted", "held", "a hold applies"),
    ("accepted", "released", "guard and tool allow"),
    ("accepted", "refused", "refusal, nobody waiting"),
    ("held", "released", "hold ends; guard and tool allow"),
    ("held", "refused", "hold ends; refusal"),
    ("held", "withdrawn", "decider or withdrawer, before the end"),
    ("held", "expired", "superseded"),
    ("released", "released", "review / effect report"),
  ), caption: [Accepted lasts only inside a verb: the same transaction holds or releases the output. When a verdict completes the acceptance and the guard or the tool refuses, the verb fails with `ToolRefused` and its transaction rolls back, so the occurrence still awaits; no transition happens. An assessment can be appended to every settled status and changes none.])
  #subsection(title: "Transitions")[
    #md-table(4, (
      [*From*], [*Trigger and guard*], [*To*], [*Entries appended*],
      [nothing], [`recommend` or `recommend_once`, the policy readable and publishable], [recommended, then as the policy says], [`recommended`, `policy_applied`],
      [recommended], [The policy proceeds], [accepted, then held (the outcome's hold or the point's `with_hold` applies), or released, or refused], [`held`; or `released`; or `refused`],
      [recommended], [The policy asks], [awaiting], [none beyond `policy_applied`, which carries the remaining steps],
      [recommended], [The policy consults a point it has not consulted on this occurrence], [recommended, consulting it], [`policy_applied`; then the consult handler runs in the same transaction],
      [recommended, consulting P], [`inform(from: P)` with declared facts, before the deadline], [as the policy current now says], [`informed`, `policy_applied`],
      [recommended], [The policy answers `Deny`, at admission or on a consulted point's answer; or, on a bundle point, proceeds on a list every item of which was denied], [rejected, by the policy], [`policy_applied`],
      [nothing], [On a bundle point, `recommend` with an item the item policy hands over], [as the bundle policy says, never accepted while an item is out; the `handing_over` handler runs in the same transaction], [`recommended`, `policy_applied` with the pre-judgments],
      [awaiting], [On a bundle point, `decide_bundle` with a judgment that hands an item over], [waiting for returns; the `handing_over` handler runs in the same transaction], [`handed_over`],
      [recommended and consulting, awaiting or waiting for returns, with an item out], [`returned` for a handed-over item], [unchanged while another item is out or a point is consulted; after the last, waiting for returns and due at once], [`returned`],
      [waiting for returns, nothing out], [`wake`, before the deadline], [as the policy asked again says, with no earlier approval counting: accepted, then held or released; awaiting; or rejected when the delegates rejected every item], [`policy_applied`, then `held` or `released` when accepted],
      [awaiting, with an item out], [On a bundle point, `decide_bundle` judging every item that is not out], [waiting for returns], [`decided`, or `handed_over` when it hands more over],
      [awaiting], [`decide` with an approval or correction after which the eligibility is met], [accepted, then held (a hold applies) or released], [`decided` with the sets its validator held, then `held` or `released`],
      [awaiting, no item out], [On a bundle point, `decide_bundle` that hands nothing over], [accepted, then held or released, when the policy asked again on the list as it stands proceeds or its eligibility is met; awaiting under the new eligibility otherwise], [`decided`, `policy_applied`, then `held` or `released` when accepted],
      [awaiting], [`decide` with an approval after which no alternative is met], [awaiting], [`decided`],
      [awaiting], [`decide` with a rejection carrying a reason], [rejected], [`decided`],
      [awaiting], [`wake` when a step is due, before the deadline], [as the step says], [`policy_applied`, and what the outcome requires],
      [recommended, awaiting or waiting for returns], [`wake` at or after the deadline], [expired, deadline passed], [`expired`],
      [nothing], [`expect`, `expect_until`, or `record_failure` before any recommendation], [not begun; head status `pending`, due at the expectation's deadline when it has one], [`expected`, or `attempt_failed`],
      [nothing or not begun], [`expect_until` with a deadline already passed], [lapsed before it began; one settlement notice], [`expected`, `expired`],
      [not begun, with a deadline], [`wake` at or after the deadline], [lapsed before it began, head status `expired`; one settlement notice; `expect`, `expect_until`, `record_failure`, `read` and every verb that needs an occurrence are then refused with `DeadlinePassedBefore`], [`expired`],
      [nothing, or not begun before its own deadline], [`recommend` or `recommend_once` with a proposal deadline already passed], [expired, deadline passed; no policy runs; one settlement notice], [`recommended`, `expired`],
      [not begun or lapsed before it began, its deadline passed], [`recommend_once`], [expired, deadline passed; no policy runs; a settlement notice only when this write ends the record], [`expired` unless the record already holds it, then `recommended`],
      [not begun], [`happened` with a declared event about the subject], [superseded before it began, or deadline passed when its own deadline had passed; its wake-up is cancelled; `recommend_once` is then refused with `SupersededBefore`, or recorded expired after a deadline], [`expired`],
      [held], [`happened` with a declared event about the subject], [expired, superseded; the hold's wake-up is cancelled and nothing is released], [`expired`],
      [recommended or awaiting], [`happened` with a declared event about the subject], [expired, superseded; or deadline passed when already lapsed], [`expired`],
      [held], [`wake` at or after the hold's end], [released, or refused when the guard or the tool refuses], [`released` or `refused`],
      [held], [`withdraw` by the decider, or `withdraw_as` by the decider or a withdrawer, before the hold's end], [withdrawn], [`withdrawn`],
      [released], [`report`], [released], [`effected`],
      [released and sampled], [`open` and `review` by someone `review` admits (#adr(66))], [released], [`opened`, `reviewed`],
      [any settled status], [`assess`], [unchanged], [`assessed`],
    ))
  ]
  #subsection(title: "Entry kinds")[
    #md-table(3, (
      [*Kind*], [*Appended by*], [*What it means*],
      [`expected`], [`expect`, `expect_until`], [A recommendation is expected under the key, about the subject, with the occurrence's own deadline when it has one; again only for an earlier deadline. Only before `recommended`.],
      [`attempt_failed`], [`record_failure`, `record_failure_with`], [A model failed under the key before any recommendation, with any evidence the application stored and the reads the model received before it failed (#adr(79)). Only before `recommended`.],
      [`recommended`], [`recommend`, `recommend_once`], [The recommendation, with point, trigger, parent, subject, requester, context and #term("term-effective-deadline"). It may follow an `expired` entry whose cause is deadline passed, and the occurrence then starts expired.],
      [`informed`], [`inform`], [A consulted point's answer as facts.],
      [`policy_applied`], [admission, `inform`, `wake`, and on a bundle point a verdict that changes the list or its judgments and the last return], [The outcome, the version that gave it, whether it sampled, and the later steps; on a bundle point at admission, each item's pre-judgment and the item policy's version; after a delegate's return, a deny records the default set it sends the bundle to.],
      [`opened`], [`open`], [A showing to a validator, with each drifted input.],
      [`expanded`], [`expand`], [What a validator opened beyond the card, as evidence.],
      [`noted`], [`note`], [What a validator brought from outside the card.],
      [`decided`], [`decide`, `decide_bundle`, `reject_bundle`], [A verdict, with the showing it was given on and the decision sets its validator held; for a bundle, the reason given per changed item, by item, written only when there are some, and each item's judgment; its #term("term-surface") when the application gave one.],
      [`handed_over`], [`decide_bundle`], [An operator's act on a bundle that hands at least one item to a delegate point: the showing, the sets held, the list as it stands after their judgments, each item's judgment with its reasons, where each handed-over item went, and the act's surface when the application gave one. Not a verdict.],
      [`returned`], [`returned`], [A delegate point's result for one handed-over item: approved, corrected, rejected or unjudged with a cause, the delegate's reason, and the list as it then stands.],
      [`verdict_refused`], [`record_refusal`], [A verdict whose release was refused and rolled back, or that a deny refused, with the policy version that denied it and the verdict's surface. It changes no status.],
      [`reviewed`], [`review`, `review_bundle`, `reject_reviewed_bundle`], [A verdict after release on a sampled occurrence; for a bundle, the reason given per changed item, written only when there are some; its surface when the application gave one.],
      [`held`], [the desk on acceptance], [The hold's end.],
      [`withdrawn`], [`withdraw`], [The decider took the held output back.],
      [`released`], [the desk on release], [The release key, the gated tool's name and the evidence its guard and release check relied on.],
      [`effected`], [`report`], [What the release did outside the database.],
      [`refused`], [the desk on release], [A refusal by the guard, the release check or the tool with nobody waiting.],
      [`expired`], [`wake`, `happened`], [Deadline passed, or superseded by a named event; also on a held occurrence or a record not yet begun, which a wake-up expires at its own deadline.],
      [`assessed`], [`assess`], [What proved true later.],
    ))
    #points([`decisions/entry.kinds` lists the twenty kind names in this order, for a store's column constraint. `Event`, `Status`, `Refusal`, `Outcome` and `Eligible` may gain variants in a minor release, so code that matches them keeps a catch-all branch.])
  ]
  #subsection(title: "Refusals and their dispositions")[
    #points([`decisions.disposition(refusal)` classifies every refusal by one of four meanings, so a caller or a runtime decides what to do without reading text (#adr(21), #adr(39)). `Transient` is contention or a store whose outcome is unknown: deliver again soon, uncounted. `Retry` may pass on another try or may never pass: deliver again after a backoff, counted, and set aside when the attempts are used. `Poisoned` needs an operator while the occurrence still waits for what the job was delivering: set the job aside, never drop it. `Final` means the occurrence moved on or the job can never apply to it: the job is done. Every variant is named in the classification, so a new one cannot be classified by accident.])
    #md-table(4, (
      [*Refusal*], [*Returned when*], [*Disposition*], [*What the caller does*],
      [`UnknownOccurrence`], [No occurrence of this desk's point has the id; the id belongs to another point.], [Final], [Check the id and the desk.],
      [`NotRecommended(attempts)`], [The key holds only failed attempts.], [Final], [Decide on a retry from the attempts' failures.],
      [`SupersededBefore(event)`], [`recommend_once`, `record_failure`, `expect` or a read on a key a newer event superseded before it began.], [Final], [Drop the trigger: its work is moot.],
      [`DeadlinePassedBefore(deadline)`], [`expect`, `expect_until`, `record_failure`, `record_failure_with`, `read` or a verb that needs an occurrence, on a key whose own deadline passed by the store clock before it began. Never from `recommend_once`, which records a late recommendation expired.], [Final], [Drop the trigger: nothing can be decided any more.],
      [`NotAwaiting`], [The occurrence is not waiting for this: it settled without a verdict, it lapsed, it waits for a consulted point, or it is a bundle that waits only for handed-over items.], [Final], [Read it; nothing can be decided.],
      [`AlreadyDecided(by)`], [A verdict settled it; also `open` on such an occurrence.], [Final], [Tell the validator who decided.],
      [`NotEligible`], [`decide`, `open` or `resume` by a validator no alternative admits: holding no set it waits for, the requester or own-act recommender under someone-else eligibility, or one who already approved the standing output; or a review by someone who may not review.], [Final], [Show the card to someone else.],
      [`VerdictNotAllowed`], [A correction on a point that allows none.], [Final], [Approve or reject.],
      [`ReasonRequired`], [A rejection or correction with an empty reason category.], [Final], [Supply a category.],
      [`NoteRequired`], [The reason is missing context and the validator wrote no note.], [Final], [Note what was missing, then decide.],
      [`NeverShown`], [The card or ticket names no recorded showing to its holder.], [Final], [Open the card.],
      [`OutputChanged`], [Someone else corrected the output after this card was shown, by a verdict or by a review, or on a bundle handed an item over or a delegate returned one, whatever the occurrence has become since: `decide` and `resume` refuse the card alike (#adr(11)); also `review` and `review_bundle` on such a showing.], [Final], [Open the card again.],
      [`NotHeld`], [`withdraw` on an occurrence not on hold, or after the hold ended by the store clock.], [Final], [Nothing can be withdrawn.],
      [`NotTheDecider`], [`withdraw` by someone other than the decider, or `withdraw_as` by someone who is neither the decider nor a withdrawer.], [Final], [Ask the decider or a withdrawer.],
      [`NotReleased`], [`report` before a release.], [Final], [Nothing outside can have happened.],
      [`NotSampled`], [`review` on an occurrence not sampled or not released; `open` on one the policy released unsampled.], [Final], [Nothing to review.],
      [`NotSettled`], [`assess` on an occurrence that has not settled.], [Final], [Assess after it settles.],
      [`NotConsulting`], [`inform` when the occurrence does not wait for that point.], [Final], [Drop the answer.],
      [`UnknownItem(item)`], [A bundle verb with a reason for an item in neither the list shown nor the final list.], [Final], [Give reasons only for items of the two lists.],
      [`ReasonGivenTwice(item)`], [A bundle verb with two reasons for one item.], [Final], [Give one reason per item.],
      [`ReasonMissing(item)`], [`decide_bundle` or `review_bundle` that corrects, removes or adds an item without a reason for it, or `decide_bundle` that overrides a pre-judgment without one.], [Final], [Give a reason for every change and every override.],
      [`ItemUnjudged(item)`], [`decide_bundle` whose judgment leaves out an item the item policy left to a person.], [Final], [Judge every item that needs a person.],
      [`BadJudgment(fault)`], [`decide_bundle` with a judgment that names an item the list does not hold, adds one it holds, or hands an item to a point the bundle point does not declare.], [Final], [Build the judgment from the card again.],
      [`ReservedParent(bundle)`], [`recommend` or `recommend_once` with a proposal that hangs from a bundle (`ParentBundle`), the parent only `take` records.], [Poisoned], [Hang the proposal from a run or from the occurrence that consulted it.],
      [`NothingLeft`], [`decide_bundle` with a judgment that removes every item.], [Final], [Reject the list instead.],
      [`PolicyDenies(reason)`], [A verdict that would leave a list the policy denies.], [Final], [Change the list or reject it; keep the attempt with `record_refusal`.],
      [`NotHandedOver(key)`], [`returned` with a return no item is out for under its delegate key: nothing was handed to that point under it, the item returned already or was handed over again since, or the bundle settled.], [Final], [Drop the return.],
      [`ItemHandedOver(item)`], [`decide_bundle` whose judgment names an item that is out with a delegate point.], [Final], [Judge the other items; the delegate judges this one.],
      [`ToolRefused(reason, rollback)`], [The guard, the release check or the gated tool answered `Refuse` in the verdict's transaction.], [Final], [Roll back, then pass the rollback token to `record_refusal` in a new transaction.],
      [`ToolUnsure(reason)`], [The guard, the release check or the gated tool answered `Unsure`: it could not tell. Nothing is recorded as refused.], [Retry], [Roll back and try again later.],
      [`ConsultFailed(point, reason)`], [The consult handler failed to ask the point.], [Retry], [Roll back and try again later; a handler that is never wired is set aside when the attempts are used.],
      [`HandOverFailed(point, reason)`], [The hand-over handler failed to recommend at the delegate point, or none is wired.], [Retry], [Roll back and try again later.],
      [`ReturnFailed(reason)`], [The delegate desk's `returning` handler failed with the application's own failure; a refusal of the nested `returned` is returned as itself.], [Retry], [Roll back and try again later.],
      [`RecallFailed(point, reason)`], [The bundle desk's recall handler failed with the application's own failure; a refusal of the nested `recall` is returned as itself.], [Retry], [Roll back and try again later.],
      [`NoPolicy(reason)`], [The policy could not be read.], [Retry], [Roll back and try again later.],
      [`InvalidFacts(faults)`], [An answer with an undeclared fact or a fact of the wrong type.], [Poisoned], [An operator fixes the consulted point's answer.],
      [`KeyTaken(point)`], [A key held by an occurrence of another point.], [Poisoned], [An operator fixes the key.],
      [`Unpublishable(faults)`], [The policy read fails `publishable`.], [Poisoned], [An operator publishes a corrected version.],
      [`Unreadable(reason)`], [The record does not decode with the point's codec.], [Poisoned], [An operator sets the record aside.],
      [`Unencodable(reason)`], [The codec cannot encode an output to store.], [Poisoned], [An operator fixes the codec.],
      [`StoreFailed(error)`], [The store answered `Contended` or `Unavailable`; or `Conflict`.], [Transient; Retry for `Conflict`], [Roll back; after `Unavailable`, read the record before running the call again; a conflict that repeats is a second writer.],
    ))
  ]
  #subsection(title: "The account of an occurrence")[
    #points(
      [`occurrence.account(occurrence)` says what really happened, as a follower or an agent tells someone, and never a status in between: `Undecided` while it waits or is held and can still be withdrawn; `Done(final, key, effect)` once released, with its release key, with the latest effect report, or none while nothing is known or the latest is uncertain; `TurnedDown(by, reason)`; `Lapsed(cause)`; `TakenBack(by)`; `Blocked(reason)` when the guard, the check or the tool refused.],
      [`occurrence.decided_by(occurrence)` names who answers for the outcome: `ThePolicy(version)` or `APerson(subject)`, the validator who accepted, rejected or withdrew it, also for an output the tool later refused. It is `None` while the occurrence waits and when it expired, since nobody decided.],
    )
  ]
  #subsection(title: "What is safe to repeat")[
    #md-table(2, (
      [*Verb*], [*Repeated*],
      [`recommend_once`], [Returns the same occurrence and writes nothing.],
      [`decide`], [The same verdict on the same card or ticket returns the occurrence and runs nothing, once it has moved on or while that approval still counts. A newly opened card is a new showing.],
      [`wake`], [Writes nothing when nothing is due; returns `NotDue(until)` with a future time or `NothingDue`.],
      [`happened`], [Supersedes only what has released nothing and has not been superseded, so a repeated event finds nothing more.],
      [`expect`, `expect_until`], [Records the expectation once; again only for an earlier deadline; on a key that already holds a recommendation it does nothing.],
      [`inform`], [A second answer from the same point is `NotConsulting`.],
      [`withdraw`, `review`], [A second call is `NotHeld` or `NotEligible`.],
      [`resume`, `read`], [Write nothing.],
      [`open`], [Returns the validator's latest showing when nothing but showings was recorded after it and the inputs drifted no further; records a new showing otherwise (#adr(66)). `showing(occurrence, by:, latest:)` is this rule, and `open` applies it (#adr(76)).],
      [`report`, `assess`, `note`, `expand`], [Append again each time; the latest effect report counts. `assess` is refused with `NotSettled` before the occurrence settles (#adr(25)).],
      [`record_failure`], [Records one attempt per call while nothing is recommended, so a repeated call records the attempt again; it writes nothing once a recommendation exists.],
      [`record_refusal`], [The same rollback token twice appends once and returns the occurrence (#adr(27)).],
    ))
  ]
])

#section(title: "Cards and verdicts", lead: "A verdict is given on a card, a card is a recorded showing, and a showing binds the verdict to the output it showed.", body: [
  #entity(id: "card", title: "Card", description: [An occurrence as it was shown to one validator. Opaque; only `open` and `resume` construct one.], kind: "value-object", owner: "decisions desk", lifecycle: "immutable", domain: "record", tint: "violet")[
    #attribute(name: "Occurrence", type: "The occurrence as shown", provenance: "derived")[Every entry up to the card's last action.]
    #attribute(name: "Holder", type: "Validator", provenance: "authored")[Who the card was shown to, with the sets held in the session.]
    #attribute(name: "Seen", type: "Sequence number of the showing", provenance: "derived")[The `opened` entry; with the occurrence id it is the ticket.]
    #attribute(name: "Allowed verdicts", type: "The point's verdicts", provenance: "derived")[What a client may offer.]
    #attribute(name: "Surface", type: "Optional surface", provenance: "authored")[What the verdict given on the card comes through, set by `through`; none on a card from `open` or `resume`.]
  ]
  #points(
    [`open(occurrence:, by:, latest:)` opens only an occurrence a verdict can be given on, and records the showing: one awaiting verdicts, to a validator the eligibility admits, or one released and sampled, for its review, limited to the point's reviewers when it names a set. It refuses with `NotEligible`, as `decide` would, anyone no alternative admits (#adr(40)). Any other occurrence is refused with what a card would run into: `AlreadyDecided(by)` when a verdict settled it, `NotSampled` when the policy released it unsampled, and `NotAwaiting` otherwise (waiting for a consulted point, expired, withdrawn, refused, or lapsed). A queue page read before the lock learns it here (#adr(33)). To send a verdict again after a lost reply, resume the card from its ticket.],
    [The showing records every input, a context reference or a read, whose current revision as `latest` gives it differs from the revision the model had. Drift says only that the content differs now: it cannot tell a change in the world from one the release itself caused.],
    [`showing(occurrence, by:, latest:)` is the ticket of the validator's latest showing while `open` would return it again, and `None` when `open` would record a new showing. It is the rule `open` applies, so an application that asks whether a card it would present is the showing already recorded calls it instead of restating the rule. It reads only the occurrence it is given and says nothing about whether `open` would admit the validator; a ticket from an occurrence that is out of date is refused by `resume` under the lock (#adr(76)).],
    [`ticket(card)` is the occurrence id and the showing's sequence number: what a page or another system keeps between requests. `resume(ticket, by:)` returns the same card and writes nothing. It refuses a ticket that names no showing to that validator (`NeverShown`), a lapsed occurrence (`NotAwaiting`), a ticket shown before another validator's correction (`OutputChanged`), and, while the occurrence awaits, a holder the eligibility does not admit (`NotEligible`), unless their verdict on that showing still counts toward the output that stands: then the card is returned so the same verdict can be sent again.],
    [`expand(card, read:, result:)` records what the validator looked up beyond the card as captured evidence; `note(card, text)` records what they know from outside it. Both refuse a lapsed occurrence and return the next card.],
    [`decide(card, verdict)` checks, in order: a recorded showing to the holder at the card's `seen`; the deadline by the store clock; that no one else corrected the output after that showing; eligibility; and that the point allows the verdict, a rejection or correction has a reason category, and a missing-context reason has a note by the same validator.],
    [`through(card, surface)` says what the verdict given on the card comes through, such as `"desk"` or `"mcp:claude-desktop"`, and `surface(card)` reads it back. Every entry that records a person's judgment given on the card carries it: `decided`, `reviewed`, `handed_over`, and `verdict_refused` through the rollback token, whichever way the verdict was refused (at release, or by a policy's deny). The card is the one source: the verdict path, the review path and the one function that builds a rollback token read it from the card, so no path passes it by hand. A `returned` entry carries none, because the person's act is the delegate's own `decided` entry on the delegate occurrence, which has it; a showing, an expansion and a note carry none, because they are not judgments. The library never reads it: no verb, policy, tally or replay depends on it, so what it means and how it is spelled stay the application's. Because it decides nothing, `through` never fails and never costs a person their verdict: an empty text names no surface and leaves the card with none, so the record has one form for "no surface", and a text longer than a surface holds is cut, so an entry cannot grow without limit. An act given on a card without one is stored with no `surface` member, and an entry written before surfaces existed reads with none. The same verdict or hand-over sent again through another surface stands and keeps the surface it was first given through, and the same refusal recorded again appends nothing. `occurrence.verdicts` and `occurrence.reviews` give each verdict with who gave it and its surface, and the export reads the same two functions (#adr(81)).],
    [Each `decided` entry records the decision sets its validator held when they gave it. An approval of the standing output is credited with those sets; a correction replaces the standing output and counts as its author's approval of the new one, and approvals of the earlier output stop counting.],
    [Eligibility is evaluated per alternative over the approvals so far (`occurrence.is_met`). `AnyoneHolding(set)` is met by one approval from a holder of the set, `SomeoneElseHolding(set)` by one from a holder who neither asked nor recommended it as their own act, `Several(count, of)` by `count` different approvers each admitted by `of`, and `Either(list)` when any one alternative is met. A `Several` inside another `Several` and an `Either` with no alternative cannot be built: `policy.new` refuses them (`NestedSeveral`, `EmptyEither`; #adr(41), #adr(59)). So `Either([Several(2, AnyoneHolding("finance")), AnyoneHolding("head")])` accepts on two finance approvals or one by the head, never on one finance approval (#adr(29)). A validator may decide when any alternative admits them (`occurrence.admits`).],
    [A validator who approved the standing output may not approve again, reject or correct it (`NotEligible`); after someone else corrects it they decide again on the new output.],
    [A verdict is bound to its #term("term-showing") so that it is never counted for an output the validator did not see (#adr(11)).],
    [`SomeoneElseHolding(set)` excludes the requester and a person who recommended as their own act, so a recommendation by one person asked for by another excludes both.],
  )
  #behavior(title: "A stale card cannot approve a correction it never showed", area: "Verdicts", level: "boundary")[
    #given[A validator holds a card shown before another validator corrected the output.]
    #when[The validator gives a verdict on that card, directly or through its ticket.]
    #then[The verdict is refused as given on a changed output, and nothing is written.]
    #then[The validator can open the card again and decide on the output that stands.]
  ]
  #behavior(title: "A verdict after the deadline is refused", area: "Verdicts", level: "boundary")[
    #given[An occurrence whose deadline has passed by the store clock, and whose expiry wake-up has not been delivered.]
    #when[A validator opens, notes, expands, resumes or decides it.]
    #then[The verb is refused as not awaiting, and nothing is written.]
  ]
  #behavior(title: "A verdict sent again stands", area: "Verdicts", level: "boundary")[
    #given[A validator's verdict on a card committed and the reply was lost.]
    #when[The same verdict is sent again on the same card or ticket.]
    #then[The occurrence is returned as it stands and nothing runs again.]
    #then[Another validator's verdict on the settled occurrence is refused with who decided.]
  ]
])

#section(title: "Gated tools and release", lead: "An accepted output passes its guard and reaches its executor once, inside the transaction that records the release.", visual: sequence(
  title: "A refusal at release rolls back and is kept on the record", participants: (
    (id: "app", label: "Caller", shape: "control"),
    (id: "desk", label: "Desk", shape: "participant"),
    (id: "store", label: "Store", shape: "database"),
    (id: "tool", label: "Gated tool", shape: "boundary"),
  ), steps: (
    seq-msg("app", "desk", "decide(card, Approve) in transaction 1"),
    seq-msg("desk", "store", "load and lock; read the clock"),
    seq-msg("desk", "store", "savepoint"),
    seq-msg("desk", "tool", "guard(subject), check(to_release), execute(released)"),
    seq-msg("tool", "desk", "Error(Refuse(reason)) after writing", dashed: true),
    seq-msg("desk", "store", "roll back to the savepoint"),
    seq-msg("desk", "app", "ToolRefused(reason, rollback)", dashed: true),
    seq-note("app", "transaction 1 rolls back; the occurrence still awaits"),
    seq-msg("app", "desk", "record_refusal(rollback) in transaction 2"),
    seq-msg("desk", "store", "append verdict_refused"),
  ), caption: [The rollback token carries the point, the occurrence, the validator, the showing, the verdict and the reason. Only the desk makes one, so the record can show only a refusal that happened.],
), body: [
  #points(
    [A gated tool is `Gated(name:, guard:, execute:)`. `drives` picks the tool from the final output, so a point whose output has variants drives one tool per variant. The guard receives the transaction and the subject and returns the evidence it relied on. The executor receives a `Released(output)`. Each of the guard, the release check and the executor fails with `vocabulary.Stop`: `Refuse(reason)` refuses this release for good; `Unsure(reason)` says it could not tell, such as a lost connection (#adr(37)). The port's `atomically` carries the `Stop` back typed, so no adapter can turn one into the other (#adr(67)).],
    [Release runs, inside the port's savepoint (`atomically`), the guard, then the release check the desk was given with `checking`, then the executor. The check receives a `ToRelease(output, subject, context, key)` value, which no executor accepts, so it can compare a fact of the world with the output without being able to perform the effect; `Released` is built only for the executor (#adr(38)). When all succeed the desk appends `released` with the release key, the tool's name, and the evidence the guard and the check relied on. An executor must not keep the `Released` value beyond its call.],
    [`Unsure` from any of the three rolls the savepoint back, records nothing as refused, and fails the verb with `ToolUnsure(reason)`, so the caller or a runtime tries again, counted. `Contended(detail)` says the tool wrote nothing and may be sent again at once (a lock of its own waited too long or deadlocked, or a verb it ran was contended): the savepoint rolls back, nothing is recorded, and the verb fails with `StoreFailed(Contended(detail))`, delivered again uncounted. A tool that runs a verb answers that verb's refusal with `decisions.stop_for(refusal)`, which keeps contention, a tool that could not tell, and a refusal for good apart (#adr(73)). `Refuse` undoes what the tool wrote and is a refusal: with a validator present the verdict rolls back (`ToolRefused`); with nobody waiting the occurrence ends `refused`. The guard's parameters carry no output, but a `drives` function can close over the output when it builds the gated tool; a check that needs the output belongs in the release check, where its evidence is recorded, and a threshold on the output alone belongs in the policy (#adr(31)).],
    [What a refusal does depends on who waits. When a verdict completed the acceptance, the verb fails with `ToolRefused(reason, rollback)` so the verdict's transaction rolls back and the occurrence keeps waiting. When the policy proceeded or a hold ended, nobody waits, and the occurrence ends `refused` with the reason.],
    [A released output exposes its output, its release key (`release:` and the occurrence id), its subject, its occurrence id, its parent and its decider. The executor cannot construct one or hand one on; the fixtures `build_a_released_value` and `execute_with_a_bare_output` fail to compile.],
    [An effect outside the database is three pieces: the executor writes an instruction beside the release; something performs it under the release key; and `report(effect:)` records whether it was performed with a receipt, not performed, or uncertain. An uncertain effect is settled only by looking it up by the release key, and the latest report counts.],
    [A guard that needs an outside fact does not call the network in the verdict's transaction. A check captures the fact as evidence first; the guard reads that evidence, judges its age, and returns it, so the release names what it relied on. A provider that is down refuses the release with a reason that says so.],
  )
  #subsection(title: "Hold and withdrawal")[
    #points(
      [A point with a hold appends `held(until)` on acceptance instead of releasing. The point's `with_hold` holds every acceptance. A policy outcome `Proceed(sample:, hold:)` that carries a hold is used instead for what the policy accepted by itself: an undo window on autonomous decisions, published as data with the policy version. `policy.new` refuses a hold of zero or less (`NonPositiveHold`). When the hold ends, `wake` runs the guard, the release check and the tool against the world as it is then and releases or ends `refused`; a refusal then never reaches the validator who approved, who was already answered. A newer event declared with `superseded_by` supersedes a held occurrence: its wake-up is cancelled and nothing is released (#adr(49)).],
      [`withdraw(by:)` lets the decider take the output back while the store clock is before the hold's end. The decider is the validator whose verdict accepted it, or the person whose own act the policy let proceed; for an output the policy accepted from a model that is nobody. `withdraw_as(by: validator)` also admits a holder of the set the point names with `withdrawn_by` (`NotTheDecider` for anyone else). After the end both are refused with `NotHeld`, whether or not the wake-up was delivered (#adr(30)).],
    )
    #behavior(title: "A withdrawal after the hold ended is refused", area: "Release", level: "boundary")[
      #given[A held occurrence whose hold has ended by the store clock and whose wake-up has not been delivered.]
      #when[The decider withdraws it.]
      #then[The withdrawal is refused as not held and nothing is written.]
      #then[The next wake-up releases it or ends it refused.]
    ]
  ]
])

#section(title: "Time", lead: "The record carries every time that matters, and the store clock decides when it is reached.", body: [
  #points(
    [Every verb reads the store clock after `load` has locked the occurrence, reduces it to whole milliseconds (rounded down), and never uses a time earlier than its last entry. A verb that waited for the lock is stamped with when it ran. Every time the desk stores, schedules or puts on a head is a whole millisecond, so an adapter with a finer clock cannot store a time a wake-up or a head would not match.],
    [The deadline is fixed on the record: on the expectation when the application gives one, and as the #term("term-effective-deadline") on the recommendation. A deadline of the occurrence's own and one from the point's validity fold into one deadline, with one wake-up and one cause; once recommended, the same refusals apply. A deadline ends the wait for a decision, not a hold: an occurrence accepted and held before it is released when the hold ends; a guard or a release check enforces the deadline where nothing may happen after it. An undecided occurrence at or after its deadline is lapsed: every verb that shows or writes on it refuses with `NotAwaiting`, `inform` refuses, and `happened` records `expired` as deadline passed, which is what ended it.],
    [`wake(occurrence:)` acts only on what is due by the store clock: a held occurrence whose hold ended is released; a lapsed occurrence expires; a lapsed record not begun expires and the answer is `LapsedBefore(pending)`. On a bundle whose last handed-over item returned and whose policy has not answered since, it asks the policy again (#adr(78)). On an awaiting occurrence it applies, in order, the passed steps of the timeline, and stops at the first that proceeds, denies, consults a point not yet consulted, or asks for what the approvals given so far already meet; otherwise it applies the last passed step. On a bundle with an item that still needs a person a step that proceeds decides nothing, since applied it would only ask the eligibility that stands, so a later step that denies is not skipped for it (#adr(78)). So a wake-up delivered late reaches the outcome one delivered on time would have, and a step that asks for what the standing approvals meet accepts (#adr(42)). Otherwise it writes nothing and returns `NotDue(until)` with the next time, always in the future, or `NothingDue`.],
    [`waker(desk)` is `wake` with the output type erased, as `#(point name, handler)`, so one job handler serves every point. The handler returns `None` when the job is done and `Some(until)` when it must be delivered again at `until`.],
    [The store clock, not the arrival of a job, decides whether a deadline or a hold has passed (#adr(8)). A #term("term-wake-up") only asks the desk to look.],
    [The desk compares the occurrence's wake times (`occurrence.wake_times`: the hold's end, or the deadline and each step at or before it; `occurrence.pending_wake_times` for a record not begun: its deadline) before and after every verb, and calls the port's `schedule` when they differ. A settled occurrence has none, so settling cancels its wake-ups.],
  )
  #behavior(title: "An occurrence expires at its own deadline", area: "Time", level: "boundary")[
    #given[A key expected with its own deadline, on a point that declares no validity or a longer one.]
    #when[The store clock reaches the deadline, before or after the recommendation.]
    #then[The record expires as deadline passed, by the wake-up or by the recommendation that comes after it.]
    #then[A verdict, a failed attempt or another expectation for the key is refused, and nothing is written.]
    #then[A key expected with `expect` alone has no deadline until it is recommended.]
  ]
  #behavior(title: "A wake-up that arrives early says when to come back", area: "Time", level: "boundary")[
    #given[A held occurrence whose hold has not ended by the store clock.]
    #when[A wake-up for it is delivered.]
    #then[Nothing is written and the answer names the hold's end, a time in the future.]
  ]
])

#section(title: "The world: superseding and consulting", lead: "Events about a subject expire what waits for it, and a policy may ask another point first.", body: [
  #points(
    [`happened(event, about:)` does nothing unless the point declares the event with `superseded_by`. It first loads the subject lock for the point and the subject, then asks the port for the point's records about the subject that have released nothing (pending, recommended, awaiting or held), in ascending id order so every transaction locks them in one order. It supersedes each: a record that has not begun (expected, or holding only failed attempts) is superseded before it began, or expires as deadline passed rather than superseded when its own deadline had passed, and in both cases its wake-up is cancelled and its key is reported in `not_begun`; an undecided occurrence expires, as deadline passed when it had already lapsed; a held occurrence expires and its hold's wake-up is cancelled, so nothing is released. A released occurrence is untouched. It returns `Supersession(expired, not_begun, unreadable)`; an unreadable record does not stop the others, and each superseded record admits one settlement notice (#adr(49), #adr(50)).],
    [A policy outcome `Consult(point)` records the answer and then calls the consult handler wired with `consulting`, in the same transaction, with a consultation: the point, the occurrence, its subject, its context and its recommendation. The handler recommends at the consulted point, whose gated tool calls `inform` on this occurrence in this transaction or a later one. A handler that fails is `ConsultFailed`.],
    [`inform(from:, facts:)` requires that the occurrence waits for exactly that point (`NotConsulting`), that every fact is declared with its type as an answer from that point (`InvalidFacts`), and that it has not lapsed. It appends the answer and reads the policy current at that moment again with the new facts. A policy that would consult the same point twice asks its default.],
  )
  #behavior(title: "One unreadable occurrence does not stop superseding", area: "Superseding", level: "boundary")[
    #given[Several undecided occurrences about a subject, one of which no longer decodes.]
    #when[A declared superseding event about the subject is reported.]
    #then[Every readable undecided occurrence expires as superseded.]
    #then[The unreadable one is reported with its reason.]
  ]
])

#section(title: "Policy as data", lead: "Every condition for proceeding without a person is a versioned value that reads only declared facts.", body: [
  #md-table(3, (
    [*Value*], [*Variants*], [*Meaning*],
    [`Policy`], [`policy.new(version, rules, otherwise)`], [Opaque. The rules are read in order and the first whose condition holds decides. `otherwise` is an eligibility: who is asked when no rule holds or a rule's condition is unknown.],
    [`Outcome`], [`Proceed(sample, hold)`, `Ask(eligible)`, `Consult(point)`, `Deny(reason)`], [Proceed without a person, optionally after a hold; wait for verdicts; ask another point first; or reject, with no person able to pass it (#adr(78)). A hold is stored as `hold_ms`; absent means no hold.],
    [`Sample`], [`Never`, `PerCent(n)`], [Which proceeding occurrences wait for a review. `policy.is_sampled` hashes the occurrence id with SHA-256, so the share is uniform whatever the ids look like and a replay samples alike (#adr(32)).],
    [`Eligible`], [`AnyoneHolding(set)`, `SomeoneElseHolding(set)`, `Either(list)`, `Several(count, of)`], [Who may give the verdict, and how many approvals it needs; `policy.approvals(Either)` is the fewest any alternative needs.],
    [`Condition`], [`OwnAct`, `Always`, `Below`, `AtLeast`, `Is`, `Known`, `All`, `AnyOf`, `Not`], [Over the recommender and named facts. `Always` holds whatever the facts.],
    [`Step`], [`Step(after, outcome)`], [A later answer after whole minutes waited.],
  ))
  #points(
    [A condition is true, false or unknown. It is unknown when a fact it compares is absent or of another type, and it stays unknown under `Not`; `Known` and `OwnAct` are never unknown. `All` is false when any part is false and unknown when any part is unknown; `AnyOf` is true when any part is true. A rule whose condition is unknown stops the reading, and the policy asks `otherwise`, whatever the later rules say. So a policy proceeds only through a rule whose condition holds, and what is unknown never proceeds (#adr(59)).],
    [The facts a policy reads are the output's declared facts, the recommendation's declared signals, the declared answers consulted points returned, `waited_minutes`, and on a bundle point the judgment counts the library declares. Each fact is read only from the source its point declares (`decisions.policy_facts`), so a signal never stands for an output fact or an answer (#adr(60)). `waited_minutes` is the whole minutes since the recommendation. A rule over the time waited makes the policy change its answer as the occurrence waits: escalation to a second set, expiry by validity, and "proceed if nobody objects within the hour".],
    [When the desk applies a policy it computes the timeline: the answer now and each later answer at every threshold of the time waited the rules name. The steps are kept on the `policy_applied` entry. A wake-up applies the next step without reading the policy again, so an occurrence keeps the version it was given while it waits. The policy is read again at three moments, and the version current then applies: a consulted point's answer, a verdict on a bundle point that changes the list or its judgments, and the last return of a handed-over item, which ask the policy again on the list as it stands. Every `policy_applied` entry records the version that gave its answer.],
    [Publishing a version is a write wherever the application keeps it; the desk reads it through its policy function in the caller's transaction. `policy.new` refuses, with every `Malformed` it finds, a policy that no point could use: fewer than one approval, a `Several` inside another `Several` (an inner count would be ignored), a hold of zero or less on `Proceed` (`NonPositiveHold`), an `Either` with no alternative (the occurrence would wait in no queue), a sample outside 0 to 100. `policy.decoder` builds through it, so a stored malformed policy does not decode. `publishable(point, policy)` lists every fault that depends on the point: an undeclared fact and a fact compared as the wrong type. The desk checks it again on every read and refuses with `Unpublishable`.],
    [#adr(13) records why the policy is data rather than code, and why it is checked against the point's #term("term-declared-fact") list.],
    [A policy is plain data. `to_json` and `decoder` round-trip it, and a policy read back is equal to the one written: `Never` is stored as a null sample and `PerCent(0)` as zero.],
    [Typed fact keys (`fact.number`, `fact.text`, `fact.flag`) carry a fact's name and type. A policy written in Gleam with `policy.below`, `policy.at_least`, `policy.is` and `policy.known` uses the key the point declared, so a misspelt name or a number rule on a text fact does not compile.],
  )
  #behavior(title: "A model cannot answer for a consulted point", area: "Policy", level: "interface")[
    #given[A point that declares `cleared` as the answer of `compliance`, and a policy that consults `compliance` until `cleared` is known.]
    #when[A recommendation arrives whose signals say `cleared` is true.]
    #then[It is refused with `InvalidFacts`; nothing is recorded or released.]
    #then[Without that signal it waits for `compliance`, and only `inform` from `compliance` can give `cleared`.]
  ]
  #behavior(title: "A recommendation without its score asks a person", area: "Policy", level: "interface")[
    #given[A policy "ask `risk` when the risk is at least 0.5, else proceed", with `risk` as its default.]
    #when[A recommendation arrives with no risk signal.]
    #then[The occurrence waits for a holder of `risk`; nothing is released.]
  ]
])

#section(title: "Models and reads", lead: "A model is a function of its context and its sources, and the record holds the reads it received.", body: [
  #md-table(3, (
    [*Constructor*], [*Reads recorded*], [*For*],
    [`model.new(call)`], [Observed: every read the sources answered while it ran.], [A rule, a classifier, one provider call.],
    [`model.over(reader, decide)`], [Observed.], [A model that decides from a typed context its reader builds.],
    [`model.reporting(call)`], [Reported: the reads on its recommendation, believed.], [An agent loop whose tool can read and then fail.],
    [`model.over_reporting(reader, decide)`], [The reader's reads observed, and the reads `decide` reports.], [An agent that starts from a typed context.],
    [`model.cascade(stages)`], [The reads of the stage that answered. Each stage that abstained before it is in the explanation, `Cascaded(first, rest, answer)`, with its reads and the reason it declined; the explanation names at least one abstention, since a cascade whose first stage answers keeps that stage's explanation (#adr(79)). `vocabulary.abstained(explanation)` lists the abstentions in the order the stages ran, through a cascade inside a cascade, and `vocabulary.answering(explanation)` gives the explanation of the stage that answered; the model, the export and an application read a cascaded explanation through these two.], [Cheap stages first. A stage is a model, run as `model.run` runs it, so its reads are counted as its constructor says: a reporting stage is believed also when it reports no reads, and a read its tool made and lost is on no record. A stage abstains in one way, by failing with the cause `Declined` and no evidence; any other failure, or a decline that names evidence, stops the cascade. No answer is `Declined`.],
  ))
  #points(
    [`model.run` is the only way to call a model; the fixture `call_a_model_without_run` fails to compile. It puts the reads the model received on the recommendation, contains a model that raises as `Raised`, leaves nothing it set up behind, and answers a read made after the model returned without recording it.],
    [Each read is kept once, in the order first received: a run reads a snapshot, so a read made twice received one content and says nothing the first did not. A recommendation, an abstention and a failure each hold their reads once, `run` keeps them so, and the stored form writes a list given a read twice with it once; an entry written before 0.5 that holds a read twice is read back with the repeat collapsed into the first, and one read with two contents falls under the export's refusal (#adr(84)). Their number is bounded by the distinct reads the model made, not by a count: the record is the data a system learns from, so a `recommended` or `attempt_failed` entry grows with the distinct reads its model made, and a model that reads in a loop under new arguments is bounded by its own loop. A reason the library takes from a model on its own is bounded: the reason of a raise and the reason a cascade stage declined with are cut to `model.max_reason_bytes`. A read the recommendation names and that was also observed is kept in its observed place, so a model that runs another model inside it keeps the inner reads where they were read. A model keeps its way of counting inside another model: while a reporting model runs, the models around it observe nothing, and when it ends they receive what it reported, in the place it ran. So a read a reporting model asked for and did not report is on no record, alone, as a stage of a cascade or inside an observed model, and an observed model that runs a cascade receives the answering stage's reads and none of a stage that abstained (#adr(79)). A model that fails keeps the reads it received before it failed in its failure's `reads` (set by `run` for an observed model, named by the model for a reporting one), and `record_failure` puts them on the failed attempt apart from its evidence; a reporting model that raises reports none (#adr(79)).],
    [A run reads a snapshot. Within one outermost `model.run`, a read of a name and argument that already answered answers again with the content it gave first, whoever makes it: a later stage of a cascade, a model run inside the model, a tool reading through the `Sources` from a process of its own, an isolated child. The snapshot travels in the `Sources` the model is handed; a run inside a run in the same process reads through the outer one, and a run in another process takes its own over sources that read through it, so it answers as the outer one does. A read that failed is not remembered, so a retry receives what the source answers then. A model that must see a value change within one run reads it under another argument, such as `read("job", id <> "#3")`. A read made after the run ended is answered by the sources and neither remembered nor recorded. So one run never receives two contents for one read, and a replay that answers a read by its name and argument gives every reader what it received (#adr(82)). `model.carried(body)` carries the runs under way around the caller to another process: a model run there counts its reads in them, suspends them while a reporting model runs, and reads through their snapshot, as if it ran in the caller; the isolated runtime runs its child so (#adr(85)).],
    [`Sources` has `resolve`, for a context reference, and `read`, for a named read with one argument that returns the content with its evidence reference. `model.capture` fetches from an outside system, stores the response as evidence under a reference whose revision is the SHA-256 digest of the content (`model.digest`), and only then returns it; a failed fetch stores nothing. `model.recorded` answers from a record and from nothing else: anything it does not hold is `NotRecorded`, and a read answers with the content the record holds for its name and argument. A record a run wrote holds one content for each (#adr(82)), and the export refuses a record that holds two (#adr(83)).],
  )
  #md-table(3, (
    [*Cause*], [*Meaning*], [*A retry can help*],
    [`NotRecorded(read, argument)`], [The record holds no answer; under replay the example is unanswerable.], [No],
    [`ReadFailed(read, argument, reason)`], [A source failed to answer.], [Yes],
    [`Deadline(after)`], [No answer within the deadline.], [Yes],
    [`ProviderFailed(provider, reason)`], [The model's provider could not be reached or answered with an error.], [Yes],
    [`Raised(reason)`], [The model raised.], [Yes],
    [`Undecodable(reason)`], [The answer does not decode as the output.], [Yes],
    [`Declined(reason)`], [The model declined, or no cascade stage answered.], [No],
  ))
  #points([`model.retryable(cause)` answers the last column. A failure has one shape, `model.Failure(cause, evidence, reads)`: why, the evidence the model stored about it, and the reads the model received before it. A source and a model fail with the same type, so a model passes a source's failure on unchanged, and `model.failure(cause)` builds one with no evidence and no reads. No function wraps or unwraps a failure: a caller reads the three fields. A failed attempt is recorded with `record_failure` in a transaction of its own; #adr(9) records why reads are counted as received, #adr(10) why failures are recorded, and #adr(79) why a failure keeps its reads.])
])

#section(title: "The card as a document", lead: "A card shows the same context the model had, resolved from the record, and crosses a process boundary as JSON.", body: [
  #points(
    [`view.of(card, content:)` builds what a card shows. `content` is a `model.Resolver`, the one type the card, the context and the export take: it resolves a reference to the evidence it names, the content as it was read whatever the world says now, or `NotRecorded`. The point's name and verdicts come from the card, so a view cannot be built against the wrong point.],
    [`view.context(shown, with: reader, content:)` runs the point's reader against the record alone: the context references and the reads on the recommendation. It returns the same typed value the model's reader returned, or `NotRecorded` for a read the model never received.],
    [Drift is computed when the card is opened: every context reference and every read whose `latest` revision differs is recorded once on the showing with its newer revision, and the view marks each such item with what it changed to. The card shows each read the record holds, once.],
  )
  #md-table(2, (
    [*Field of `decision-card.v1`*], [*Content*],
    [`format`, `occurrence`, `seen`], [The format name and the ticket.],
    [`point`, `subject`, `status`], [What the card is about and where it stands.],
    [`waiting_for`, `approvals`], [The sets it waits in; who has approved the standing output, and for each alternative of the eligibility its sets, how many approvals it has and how many it needs (`view.Approvals(by, alternatives)`), so a card under `Either` never shows one alternative's count as the whole.],
    [`context`, `model_read`], [The context items and the reads the model received, each with its reference, its content as read (null and `unavailable` when unresolved), and `changed_to`.],
    [`opened`, `notes`], [What validators opened beyond the card, and their notes.],
    [`recommendation`, `standing_output`], [What the recommender proposed, and the output a verdict on this card would be about (`occurrence.reviewed`): the standing output, or on a review card the output the last review's correction left.],
    [`verdicts`, `output_schema`], [The allowed verdicts, and the output's JSON Schema when the codec carries one, so a client can build a correction form.],
  ))
  #points(
    [The document is exactly the encoding of `view.codec(output)`, a json_blueprint codec that carries the document's JSON Schema, so a client that has the same codec decodes it typed. Decoding is faithful except for an input that could not be resolved: it is marked `unavailable` and comes back as `ReadFailed` with the reason's text. A copy of the card codec costs the document's own codecs and about twelve copies of the point's codec, and nothing else from outside the document (#adr(57)). Encoding re-reads JSON text that the point's codec and the wire forms have just written, so it parses that text without json_blueprint's limits for untrusted input, and an output of any depth or size encodes. Decoding a client's text is bounded by the limits the application passes to json_blueprint: `codec.decode_json` refuses more than 1 MiB or more than 128 levels of nesting.],
    [A verdict returns as JSON text decoded with the point's own codec (`view.verdict`); a correction whose output is not the point's output does not decode. The text is a client's, so it is read through json_blueprint within its default limits (1 MiB, 128 levels deep), a key given twice is refused, and a corrected output keeps every number exact; `wire.parse` reads a client's output the same way (#adr(61)). `view.ticket_decoder` reads the ticket back from a card document. A client needs none of the point's code to render a queue, approve or reject.],
  )
  #behavior(title: "A client's exact correction reaches the tool unchanged", area: "Verdicts", level: "interface")[
    #given[A point whose output codec is json_blueprint's exact `number`.]
    #when[A client sends the correction `12345678901234567.89` as verdict text, and it is decided.]
    #then[The recorded verdict, the occurrence read back and the output the gated tool receives all hold `12345678901234567.89`.]
  ]
  #behavior(title: "A verdict with a key given twice is refused", area: "Verdicts", level: "interface")[
    #given[Verdict text whose `t` member is given twice, once as `reject` and once as `approve`.]
    #when[`view.verdict` reads it.]
    #then[It is refused; no verdict is decoded.]
  ]
])

#section(title: "Learning", lead: "Agreement, accuracy, export and replay are folds over records; none writes and none needs a store.", body: [
  #points(
    [`learning.tally(occurrences)` counts per recommender value, and `learning.replay` judges by the same rule, so the two agreement figures have the same denominator (#adr(24)). An occurrence is judged when people let an output through to acceptance: it was accepted, held, released, or accepted and then refused by the tool. Walking its verdicts and then its reviews in order, an approval lets through the output that stands, a correction lets through its own output, and a rejection lets nothing through. The output that stands is not always what the model recommended or a person made it: on a bundle the item policy leaves out the items it pre-denied and a delegate's return changes the list, so an approval of such a list lets through the changed list and does not count as agreement with the recommendation; a person's own act counts as that person's judgment of the output they proposed. Each judged occurrence counts once. In the tally it agrees when the output let through is the recommended output.],
    [An occurrence that was rejected, or whose review rejected it, is not judged by either fold and is counted in `rejected`. Not judged and not counted: an output the policy accepted with no verdict and no review; a partial quorum that expired, since approvals that never reached acceptance are not a judgment; and a withdrawn occurrence, since withdrawing says the decider changed their mind, not what the right output was. Each assessment counts toward accuracy: right of assessed.],
    [`learning.example(occurrence, as_of:, from: archive)` exports an occurrence as known at a stated time: the entries up to then, the prompt the archive's renderer builds from the context, the content of every context reference and read (those of cascade stages that abstained first, so the cascade replays from the record alone; a run reads a snapshot, so every stage receives the content the record holds and the replay is exact (#adr(82))), reads retained elsewhere that the archive returns for the answering recommender's explanation and the record does not already hold, and what validators opened. Every example replays exactly: a record whose reads, with the archive's, hold one read by name and argument with two contents is refused with `TwoContents`, since no replay could give each of its readers what it received; only a record written before 0.5 can hold one, and a read held twice with one content is kept (#adr(83)). `example_to_json` writes it as `decision-example.v2` text, with outputs exact. Every document has the same members, the last six holding the per-item supervision a bundle's record keeps: the version of the item policy that pre-judged it (null when none did), its pre-judgments, where each item stands, every reason a person gave for an item on the bundle, the hand-overs people made and the delegates' returns. A member with nothing to say is an empty list, so a reader tells "no item policy" from "nothing to say". Each fact is written once: a delegate's reason with its return, and the item policy's hand-over as its pre-judgment. A delegate's correction is written with the command it corrected the item to, read from the list its `returned` entry left standing. Who judged at a delegate point is written as a person or as the point, whose own policy may judge with no person, so a point never reads as a validator (#adr(80)). Each exported verdict, review and hand-over a person made carries a `surface` member, the name or null, always there as every member is (#adr(81)).],
    [`learning.replay(examples, candidate, same:)` runs a candidate through `model.run` with each example as its whole world. It calls no gated tool, writes no record, and reports a candidate that raises or asks for what the record lacks as unanswered. `replay_one` and `merge` are its pure halves, for spreading examples over processes. `learning.answer(example, candidate)` is the candidate's answer on one example in that same world, so an application scores a candidate by a metric of its own without restating what the candidate may read.],
    [`learning.bundle_replay(examples, candidate)` scores a candidate on a bundle point item by item, by the rules `bundle_tally` applies to the recorded recommendation: the same final list after the reviews, the same `bundle.diff`, and the same items a person judged, so an item of the candidate's list nobody judged, one nobody saw on a pre-judged bundle, and one the recommendation held that the candidate left out and nobody judged, count as unverified and neither raise nor lower its score. An item the candidate proposed that the final list lacks counts as removed only where a person judged the list whole, in a verdict on a bundle with no item policy or in a review, because that list is the one a person left as complete; on a pre-judged bundle a person's act names items, so the absence of an item nobody saw is nobody's judgment. The list counts follow the same rule: a list no person judged is `unchecked` for the candidate as for the recommendation, whatever the candidate answered. Each item is counted once, on its bundle: a delegate's judgment reaches the tally through the bundle's `returned` entry. Over the same examples the candidate's precision and recall therefore compare with the recorded ones; a candidate that repeats the recommendation scores the sum of the recorded tallies. A proposal rejected or denied counts as the record says, and an unanswered example counts nowhere (#adr(80)).],
    [Replay judges the same occurrences as the tally, so `replay(..).tally.judged` equals the recorded tally's `judged`; the candidate agrees when its output is `same` as the output people let through. Accuracy is scored against what proved true: the truth an assessment names, or the final output when an assessment found it right; when an assessment found the output wrong with no truth named, only a candidate that repeats the wrong output is scored, as wrong.],
    [`learning.answer_under(example, policy:, point:)` says what a candidate policy would have answered for a recorded example when it was recommended, with no time waited. Beside `replay` it shows, before publishing a version, how many recorded occurrences it would have let proceed and how many of those people corrected or rejected.],
    [`learning.widened(example)` lays what validators opened beyond the card over what a candidate may read: the context as the validator saw it. What was opened is consulted before the reads: it answers a read of the same name and argument in that read's place, a read the model never made is added after the reads, and of one read opened twice with different content the last opened answers, so a widened example still holds one content per read (#adr(83)). A candidate can then be scored on what the model had and on what the person had, which tells a model that lacked an input from a model that judged badly.],
    [`learning.read_tally(examples)` says which reads a point makes: per read name, the examples that made it, and each distinct read, once for the recommendation that made it and once for each failed attempt that made it, by how its occurrence was judged under the tally's rule (agreed, corrected, rejected, unjudged) or as made by a failed attempt before the recommendation (#adr(84)). `learning.times(tally)` adds the five, so a tally cannot state a total its counts contradict. An application reads it to decide which reads to fetch before its model runs (#adr(79)). A delegate occurrence carries its bundle recommendation's reads but made none of its own, so it counts nowhere: the bundle's reads are counted once, on the bundle, and a delegate point's tally is empty (#adr(86)).],
    [Drift in a recommender's results is visible as falling agreement or accuracy per recommender value. The response is a policy version: a point is demoted from proceeding to asking by publishing it, with no code change.],
  )
])

]
