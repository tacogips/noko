module model {
  // Deletion of one family at a time, with a competitor that may start a
  // session, add a claim or write a retired id, and a crash at every step.
  // `live` stands for every protection that can appear after planning.
  type F = {
    stored: bool, live: bool, held: bool, tombstone: bool, pending: bool,
    artifact: bool, resurrected: bool,
    // The proof of ownership outside the default layout: the marker inside the
    // directory, then the record beside it. `staged` is set once the tree is
    // empty and the record step has run. `record` says the record name is taken
    // and `valid` that what holds it is the record of this directory. `swapped`
    // says the directory name holds another directory, and `lostOther` that one
    // was removed.
    marker: bool, staged: bool, record: bool, valid: bool, swapped: bool, lostOther: bool
  }
  type S = {
    fam: int -> F, mode: str, phase: str, current: int,
    touched: bool, deletedLive: bool, verdict: str
  }

  var s: S
  var input: { op: str, target: int, mode: str }

  action recordInput(op: str, target: int): bool =
    input' = { op: op, target: target, mode: "" }

  // check.py replaces one of these in a private copy. Each must then break an
  // invariant.
  pure val RECHECK = true
  pure val FENCE = true
  pure val RECORD = true

  pure val FAMILIES = Set(0, 1)
  pure val fresh: F = {
    stored: true, live: false, held: false, tombstone: false, pending: false,
    artifact: true, resurrected: false, marker: true, staged: false, record: false,
    valid: false, swapped: false, lostOther: false
  }

  action start(m: str): bool = all {
    input' = { op: "init", target: -1, mode: m },
    s' = {
      fam: FAMILIES.mapBy(_ => fresh), mode: m, phase: "idle", current: 0,
      touched: false, deletedLive: false, verdict: "none"
    },
  }

  action init: bool = {
    nondet m = Set("preview", "apply").oneOf()
    start(m)
  }

  // The gc process holds the lock of its current family from `locked` on.
  pure def gcHolds(st: S, f: int): bool = st.current == f and st.phase != "idle" and st.phase != "planned"

  action plan(f: int): bool = all {
    recordInput("plan", f),
    s.phase == "idle",
    s.fam.get(f).stored, not(s.fam.get(f).live),
    s' = if (s.mode == "apply") { ...s, phase: "planned", current: f, verdict: "planned" }
         else { ...s, verdict: "reported" }
  }

  action lock: bool = all {
    recordInput("lock", -1),
    s.phase == "planned",
    s' = if (s.fam.get(s.current).held) { ...s, phase: "idle", verdict: "busy" }
         else { ...s, phase: "locked", verdict: "locked" }
  }

  action begin: bool = all {
    recordInput("begin", -1),
    s.phase == "locked",
    s' = { ...s, phase: "inTx" }
  }

  // Recheck, then delete the rows and write the tombstone in one transaction.
  action commit: bool = {
    val f = s.fam.get(s.current)
    all {
      recordInput("commit", -1),
      s.phase == "inTx",
      s' = if (not(f.stored) or (RECHECK and f.live)) { ...s, phase: "idle", verdict: "changed" }
           else {
             ...s,
             fam: s.fam.set(s.current, { ...f, stored: false, tombstone: true, pending: true }),
             phase: "committed", touched: true, deletedLive: s.deletedLive or f.live,
             verdict: "committed"
           }
    }
  }

  action abort: bool = all {
    recordInput("abort", -1),
    s.phase == "locked" or s.phase == "inTx",
    s' = { ...s, phase: "idle", verdict: "aborted" }
  }

  // The open transaction is discarded and the locks are released.
  action crash: bool = all {
    recordInput("crash", -1),
    s.phase != "idle",
    s' = { ...s, phase: "idle", verdict: "crashed" }
  }

  // After the commit, or in a later run that finds the cleanup pending.
  pure def mayClean(st: S, f: int): bool = and {
    st.mode == "apply",
    st.fam.get(f).pending, not(st.fam.get(f).stored), not(st.fam.get(f).held),
    st.phase == "idle" or (st.phase == "committed" and st.current == f)
  }

  // Another occupant of the record name is never replaced.
  pure def proofUsable(f: F): bool = f.record implies f.valid

  // The record is durable before the marker may go.
  action stage(f: int): bool = all {
    recordInput("stage", f),
    mayClean(s, f), s.fam.get(f).artifact, s.fam.get(f).marker,
    not(s.fam.get(f).swapped), proofUsable(s.fam.get(f)),
    s' = { ...s, fam: s.fam.set(f, { ...s.fam.get(f), staged: true, record: RECORD, valid: RECORD }),
           touched: true }
  }

  action loseMarker(f: int): bool = all {
    recordInput("loseMarker", f),
    mayClean(s, f), s.fam.get(f).staged, s.fam.get(f).marker,
    not(s.fam.get(f).swapped), proofUsable(s.fam.get(f)),
    s' = { ...s, fam: s.fam.set(f, { ...s.fam.get(f), marker: false }), touched: true }
  }

  // Only a valid record of this very directory authorizes the removal of an
  // unmarked one.
  action removeArtifact(f: int): bool = all {
    recordInput("removeArtifact", f),
    mayClean(s, f), s.fam.get(f).artifact, not(s.fam.get(f).marker),
    s.fam.get(f).record, s.fam.get(f).valid, not(s.fam.get(f).swapped),
    s' = { ...s, fam: s.fam.set(f, { ...s.fam.get(f), artifact: false,
                                     lostOther: s.fam.get(f).swapped }), touched: true }
  }

  // The record cannot be dropped after the directory went: the cleanup stays
  // pending and a later run finishes it.
  action failForget(f: int): bool = all {
    recordInput("failForget", f),
    mayClean(s, f), not(s.fam.get(f).artifact), s.fam.get(f).record,
    s' = { ...s, phase: "idle", verdict: "incomplete" }
  }

  action finish(f: int): bool = all {
    recordInput("finish", f),
    mayClean(s, f), not(s.fam.get(f).artifact), proofUsable(s.fam.get(f)),
    s' = { ...s, fam: s.fam.set(f, { ...s.fam.get(f), pending: false, record: false, valid: false }),
           phase: "idle", touched: true, verdict: "finished" }
  }

  // Someone moves the directory aside and puts another under its name.
  action replaceDirectory(f: int): bool = all {
    recordInput("replaceDirectory", f),
    s.fam.get(f).artifact, not(s.fam.get(f).swapped),
    s' = { ...s, fam: s.fam.set(f, { ...s.fam.get(f), swapped: true }) }
  }

  action restoreDirectory(f: int): bool = all {
    recordInput("restoreDirectory", f),
    s.fam.get(f).swapped,
    s' = { ...s, fam: s.fam.set(f, { ...s.fam.get(f), swapped: false }) }
  }

  // Someone else takes the free record name while the marker still stands.
  action occupyRecord(f: int): bool = all {
    recordInput("occupyRecord", f),
    s.fam.get(f).artifact, s.fam.get(f).marker, not(s.fam.get(f).record),
    s' = { ...s, fam: s.fam.set(f, { ...s.fam.get(f), record: true, valid: false }) }
  }

  // A run host needs the family lock to start a session.
  action competitorStart(f: int): bool = all {
    recordInput("competitorStart", f),
    s.fam.get(f).stored, not(gcHolds(s, f)),
    s' = { ...s, fam: s.fam.set(f, { ...s.fam.get(f), live: true, held: true }) }
  }

  action competitorStop(f: int): bool = all {
    recordInput("competitorStop", f),
    s.fam.get(f).held,
    s' = { ...s, fam: s.fam.set(f, { ...s.fam.get(f), live: false, held: false }) }
  }

  // A claim needs no lock, but no other writer enters an open transaction.
  action competitorClaim(f: int): bool = all {
    recordInput("competitorClaim", f),
    s.fam.get(f).stored, s.phase != "inTx",
    s' = { ...s, fam: s.fam.set(f, { ...s.fam.get(f), live: true }) }
  }

  // The write fence refuses a retired id.
  action writeRetired(f: int): bool = all {
    recordInput("writeRetired", f),
    s.fam.get(f).tombstone, s.phase != "inTx",
    s' = if (FENCE) { ...s, verdict: "refused" }
         else { ...s, fam: s.fam.set(f, { ...s.fam.get(f), stored: true, resurrected: true }),
                verdict: "resurrected" }
  }

  action step: bool = {
    nondet f = FAMILIES.oneOf()
    any {
      plan(f),
      lock,
      begin,
      commit,
      abort,
      crash,
      stage(f),
      loseMarker(f),
      removeArtifact(f),
      failForget(f),
      finish(f),
      replaceDirectory(f),
      restoreDirectory(f),
      occupyRecord(f),
      competitorStart(f),
      competitorStop(f),
      competitorClaim(f),
      writeRetired(f),
    }
  }

  val previewChangesNothing: bool = s.mode == "preview" implies and {
    not(s.touched),
    FAMILIES.forall(f => s.fam.get(f).artifact and not(s.fam.get(f).tombstone))
  }
  val liveKept: bool = not(s.deletedLive)
  val rowsMatchTombstone: bool = FAMILIES.forall(f => s.fam.get(f).stored == not(s.fam.get(f).tombstone))
  val artifactNeedsTombstone: bool = FAMILIES.forall(f => not(s.fam.get(f).artifact) implies s.fam.get(f).tombstone)
  val finishedIsClean: bool = FAMILIES.forall(f =>
    (s.fam.get(f).tombstone and not(s.fam.get(f).pending)) implies not(s.fam.get(f).artifact))
  val retiredStays: bool = FAMILIES.forall(f => not(s.fam.get(f).resurrected))

  val recoverable: bool = FAMILIES.forall(f =>
    s.fam.get(f).artifact implies
      (s.fam.get(f).marker or (s.fam.get(f).record and s.fam.get(f).valid)))
  val replacementKept: bool = FAMILIES.forall(f => not(s.fam.get(f).lostOther))

  val safe: bool = and {
    recoverable,
    replacementKept,
    previewChangesNothing,
    liveKept,
    rowsMatchTombstone,
    artifactNeedsTombstone,
    finishedIsClean,
    retiredStays,
  }

  run report_run = start("preview").then(plan(0))
    .expect(s.verdict == "reported" and s.phase == "idle" and s.fam.get(0).stored and not(s.touched))

  run delete_run = start("apply").then(plan(0)).then(lock).then(begin).then(commit)
    .then(stage(0)).then(loseMarker(0)).then(removeArtifact(0)).then(finish(0))
    .expect(and {
      not(s.fam.get(0).stored), s.fam.get(0).tombstone, not(s.fam.get(0).pending),
      not(s.fam.get(0).artifact), s.fam.get(1).stored, safe
    })

  run late_claim_run = start("apply").then(plan(0)).then(lock).then(competitorClaim(0))
    .then(begin).then(commit)
    .expect(s.verdict == "changed" and s.fam.get(0).stored and not(s.fam.get(0).tombstone))

  run busy_run = start("apply").then(plan(0)).then(competitorStart(0)).then(lock)
    .expect(s.verdict == "busy" and s.phase == "idle" and s.fam.get(0).stored)

  run crash_before_commit_run = start("apply").then(plan(0)).then(lock).then(begin).then(crash)
    .expect(s.fam.get(0).stored and not(s.fam.get(0).tombstone) and s.fam.get(0).artifact)

  run crash_after_commit_run = start("apply").then(plan(0)).then(lock).then(begin).then(commit)
    .then(crash)
    .expect(s.fam.get(0).tombstone and s.fam.get(0).pending and s.fam.get(0).artifact)

  run resume_run = start("apply").then(plan(0)).then(lock).then(begin).then(commit)
    .then(stage(0)).then(loseMarker(0)).then(crash)
    .then(replaceDirectory(0)).then(restoreDirectory(0))
    .then(removeArtifact(0)).then(failForget(0))
    .expect(s.fam.get(0).pending and s.fam.get(0).record and not(s.fam.get(0).artifact))
    .then(finish(0))
    .expect(not(s.fam.get(0).pending) and not(s.fam.get(0).artifact) and safe)

  run resurrect_run = start("apply").then(plan(0)).then(lock).then(begin).then(commit)
    .then(writeRetired(0))
    .expect(s.verdict == "refused" and not(s.fam.get(0).stored) and safe)
}
