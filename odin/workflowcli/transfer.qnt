// Two IDs and batch imports over them. odin/workflowcli must reproduce every
// outcome, index and entry. SQLite atomicity is left to the process test.
module workflow_transfer {
  type Entry = { present: bool, live: bool, claimed: bool, revision: int }
  type Event = { op: str, batch: List[str], overwrite: bool, crash: bool, outcome: str, at: int }

  var entries: str -> Entry
  var previous: str -> Entry
  var observed: Event

  pure val ids = Set("alpha", "beta")

  pure def event(op: str, batch: List[str], overwrite: bool, crash: bool, outcome: str, at: int): Event =
    { op: op, batch: batch, overwrite: overwrite, crash: crash, outcome: outcome, at: at }

  pure def repeatedAt(batch: List[str], i: int): bool =
    batch.indices().exists(j => j < i and batch[j] == batch[i])

  pure def refusalOf(e: Entry, overwrite: bool): str =
    if (not(e.present)) "Admitted"
    else if (e.claimed) "Ownership"
    else if (not(e.live)) "Deleted"
    else if (not(overwrite)) "Exists"
    else "Admitted"

  // The first index for which the batch is refused, or -1.
  pure def firstRepeat(batch: List[str]): int =
    range(0, length(batch)).foldl(-1, (found, i) =>
      if (found == -1 and repeatedAt(batch, i)) i else found)

  pure def firstRefused(rows: str -> Entry, batch: List[str], overwrite: bool): int =
    range(0, length(batch)).foldl(-1, (found, i) =>
      if (found == -1 and refusalOf(rows.get(batch[i]), overwrite) != "Admitted") i else found)

  action init = all {
    entries' = ids.mapBy(_ => { present: false, live: false, claimed: false, revision: 0 }),
    previous' = ids.mapBy(_ => { present: false, live: false, claimed: false, revision: 0 }),
    observed' = event("init", List(), false, false, "Admitted", -1),
  }

  action importBatch(batch: List[str], overwrite: bool, crash: bool): bool =
    val repeat = firstRepeat(batch)
    val refused = if (repeat >= 0) repeat else firstRefused(entries, batch, overwrite)
    val outcome =
      if (repeat >= 0) "Repeated"
      else if (refused >= 0) refusalOf(entries.get(batch[refused]), overwrite)
      else if (crash) "Interrupted"
      else "Admitted"
    val at = if (refused >= 0) refused else length(batch) - 1
    val members = batch.indices().map(i => batch[i])
    all {
      entries' = if (outcome == "Admitted")
        ids.mapBy(id => if (members.contains(id))
          { present: true, live: true, claimed: false, revision: entries.get(id).revision + 1 }
          else entries.get(id))
        else entries,
      previous' = entries,
      observed' = event("import", batch, overwrite, crash, outcome, at),
    }

  // Facts that other writers establish on an existing row.
  action deleteEntry(id: str): bool = all {
    entries.get(id).present,
    entries' = entries.set(id, entries.get(id).with("live", false).with("revision", entries.get(id).revision + 1)),
    previous' = entries,
    observed' = event("delete", List(id), false, false, "Admitted", -1),
  }

  action claimEntry(id: str): bool = all {
    entries.get(id).present,
    entries' = entries.set(id, entries.get(id).with("claimed", true)),
    previous' = entries,
    observed' = event("claim", List(id), false, false, "Admitted", -1),
  }

  action step = {
    nondet id = oneOf(ids)
    nondet batch = oneOf(Set(List("alpha"), List("beta"), List("alpha", "beta"), List("alpha", "alpha")))
    nondet overwrite = oneOf(Set(true, false))
    nondet crash = oneOf(Set(true, false))
    any {
      importBatch(batch, overwrite, crash),
      deleteEntry(id),
      claimEntry(id),
    }
  }

  val safe = and {
    (entries != previous) implies observed.outcome == "Admitted",
    (observed.op == "import" and observed.outcome == "Admitted") implies
      ids.forall(id => entries.get(id).revision == previous.get(id).revision +
        (if (observed.batch.indices().exists(i => observed.batch[i] == id)) 1 else 0)),
    (observed.op == "import") implies
      ids.forall(id => (previous.get(id).present and (previous.get(id).claimed or not(previous.get(id).live)))
        implies entries.get(id) == previous.get(id)),
  }

  run create_run = init
    .then(importBatch(List("alpha", "beta"), false, false))

  run overwrite_run = init
    .then(importBatch(List("alpha"), false, false))
    .then(importBatch(List("alpha"), true, false))
    .then(importBatch(List("alpha"), false, false))

  run mixed_run = init
    .then(importBatch(List("alpha"), false, false))
    .then(importBatch(List("alpha", "beta"), true, false))

  run refusal_atomic_run = init
    .then(importBatch(List("beta"), false, false))
    .then(importBatch(List("alpha", "beta"), false, false))

  run interrupted_run = init
    .then(importBatch(List("alpha", "beta"), false, true))
    .then(importBatch(List("alpha", "beta"), false, false))

  run protected_run = init
    .then(importBatch(List("alpha", "alpha"), true, false))
    .then(importBatch(List("alpha", "beta"), false, false))
    .then(claimEntry("alpha"))
    .then(importBatch(List("alpha"), true, false))
    .then(deleteEntry("beta"))
    .then(importBatch(List("beta"), true, false))
    .then(importBatch(List("alpha", "alpha"), true, false))
}
