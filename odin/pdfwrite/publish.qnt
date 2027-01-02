// Quint model of the publication decision of the `noko pdf` write commands
// (docs/migration/noko-pdf-write.md, section 9).
//
// Written from the design table, independently of publish.odin. One operation
// per step. The post-state records the input of the step, so every state of a
// trace carries the op and its inputs from init onward. The replay feeds only
// those inputs to the production `pub_step` and compares the phase, the error,
// the counts, the stage flag, the permission to rename and the committed flag
// with the model after init and after every step.
//
// Out of model scope (package tests and real command tests cover them):
// descriptors, paths, byte contents, JSON, PDF rewriting and allocation.
module publish {
  type Inp = { op: str, parts: int, ok: bool }

  val MAXP: int = 1000

  val INP0: Inp = { op: "init", parts: 0, ok: false }

  var inp: Inp
  var phase: str
  var err: str
  var want: int
  var staged: int
  var stageExists: bool
  var mayCommit: bool
  var committed: bool

  action init = all {
    inp' = INP0,
    phase' = "Start",
    err' = "None",
    want' = 0,
    staged' = 0,
    stageExists' = false,
    mayCommit' = false,
    committed' = false,
  }

  action failWith(i: Inp, e: str): bool = all {
    inp' = i,
    phase' = "Failed",
    err' = e,
    want' = want,
    staged' = staged,
    stageExists' = stageExists,
    mayCommit' = false,
    committed' = committed,
  }

  action unchanged(i: Inp): bool = all {
    inp' = i,
    phase' = phase, err' = err, want' = want, staged' = staged,
    stageExists' = stageExists, mayCommit' = mayCommit, committed' = committed,
  }

  action startOp(i: Inp): bool =
    if (i.op != "Begin") failWith(i, "Order")
    else if (not(i.ok)) failWith(i, "Part_Failed")
    else if (i.parts == 0) failWith(i, "Empty")
    else if (i.parts > MAXP) failWith(i, "Too_Many")
    else all {
      inp' = i,
      phase' = "Staging",
      err' = err,
      want' = i.parts,
      staged' = staged,
      stageExists' = true,
      mayCommit' = mayCommit,
      committed' = committed,
    }

  action partOp(i: Inp): bool =
    if (not(i.ok)) failWith(i, "Part_Failed")
    else if (staged >= want) failWith(i, "Order")
    else all {
      inp' = i,
      phase' = phase,
      err' = err,
      want' = want,
      staged' = staged + 1,
      stageExists' = stageExists,
      mayCommit' = mayCommit,
      committed' = committed,
    }

  action sealOp(i: Inp): bool =
    if (not(i.ok)) failWith(i, "Seal_Failed")
    else if (staged != want) failWith(i, "Short_Batch")
    else all {
      inp' = i,
      phase' = "Sealed",
      err' = err,
      want' = want,
      staged' = staged,
      stageExists' = stageExists,
      mayCommit' = true,
      committed' = committed,
    }

  action commitOp(i: Inp): bool =
    if (i.op != "Commit") failWith(i, "Order")
    else if (not(i.ok)) failWith(i, "Collision")
    else all {
      inp' = i,
      phase' = "Committed",
      err' = err,
      want' = want,
      staged' = staged,
      stageExists' = false,
      mayCommit' = false,
      committed' = true,
    }

  action committedOp(i: Inp): bool = all {
    inp' = i,
    phase' = if (i.op == "Report") "Reported" else phase,
    err' =
      if (i.op == "Confirm") (if (i.ok) err else "Unconfirmed")
      else if (i.op == "Report") (if (i.ok or err != "None") err else "Report_Failed")
      else if (err == "None") "Order" else err,
    want' = want,
    staged' = staged,
    stageExists' = stageExists,
    mayCommit' = mayCommit,
    committed' = committed,
  }

  // After the end only the first error is kept.
  action afterEnd(i: Inp): bool = all {
    inp' = i,
    phase' = phase,
    err' = if (err == "None") "Order" else err,
    want' = want,
    staged' = staged,
    stageExists' = stageExists,
    mayCommit' = false,
    committed' = committed,
  }

  action cleanFailed(i: Inp): bool = all {
    inp' = i,
    phase' = phase, err' = err, want' = want, staged' = staged,
    stageExists' = if (i.ok) false else stageExists,
    mayCommit' = mayCommit,
    committed' = committed,
  }

  action apply(i: Inp): bool =
    if (i.op == "Clean" and not(stageExists)) unchanged(i)
    else if (i.op == "Clean" and phase == "Failed") cleanFailed(i)
    else if (phase == "Failed" or phase == "Reported") afterEnd(i)
    else if (phase == "Start") startOp(i)
    else if (phase == "Staging")
      (if (i.op == "Part") partOp(i) else if (i.op == "Seal") sealOp(i) else failWith(i, "Order"))
    else if (phase == "Sealed") commitOp(i)
    else committedOp(i)

  // A check changes nothing. It is recorded as the op "check" so the replay
  // treats it as a no-op and still compares the production state with the model.
  action check(c: bool): bool = all {
    c,
    unchanged({ ...inp, op: "check" }),
  }

  // --- simulation ---------------------------------------------------------------------

  action step = {
    nondet op = Set("Begin", "Part", "Seal", "Commit", "Confirm", "Report", "Clean", "Init").oneOf()
    nondet n = Set(0, 1, 2, 3, 1000, 1001).oneOf()
    nondet ok = Set(false, true).oneOf()
    apply({ op: op, parts: n, ok: ok })
  }

  // --- invariant, written from the design statements -----------------------------------

  val safe = and {
    // A commit needs a nonempty complete batch and leaves no stage behind.
    not(committed) or (and { staged == want, want >= 1, not(stageExists) }),
    // Permission to rename needs a sealed, complete batch without an error.
    not(mayCommit) or (and { phase == "Sealed", err == "None", staged == want, want >= 1 }),
    phase != "Failed" or not(committed),
    phase != "Reported" or committed,
    phase != "Committed" or (and { committed, not(mayCommit) }),
    staged <= want,
  }

  // --- named witnesses; the replay checks every state of every trace -------------------

  val BG: Inp = { op: "Begin", parts: 1, ok: true }
  val PT: Inp = { op: "Part", parts: 0, ok: true }
  val SL: Inp = { op: "Seal", parts: 0, ok: true }
  val CM: Inp = { op: "Commit", parts: 0, ok: true }
  val CF: Inp = { op: "Confirm", parts: 0, ok: true }
  val RP: Inp = { op: "Report", parts: 0, ok: true }
  val CL: Inp = { op: "Clean", parts: 0, ok: true }

  run one_file_run =
    init
      .then(apply(BG))
      .then(apply(PT))
      .then(apply(SL))
      .then(check(mayCommit and not(committed)))
      .then(apply(CM))
      .then(apply(CF))
      .then(apply(RP))
      .then(check(committed and phase == "Reported" and err == "None"))

  run three_parts_run =
    init
      .then(apply({ ...BG, parts: 3 }))
      .then(apply(PT))
      .then(apply(PT))
      .then(apply(PT))
      .then(apply(SL))
      .then(apply(CM))
      .then(apply(CF))
      .then(apply(RP))
      .then(check(committed and staged == 3 and err == "None"))

  run part_failure_run =
    init
      .then(apply({ ...BG, parts: 2 }))
      .then(apply(PT))
      .then(apply({ ...PT, ok: false }))
      .then(check(phase == "Failed" and err == "Part_Failed" and stageExists and not(mayCommit)))
      .then(apply(CL))
      .then(check(not(stageExists) and not(committed)))

  run short_batch_run =
    init
      .then(apply({ ...BG, parts: 2 }))
      .then(apply(PT))
      .then(apply(SL))
      .then(check(phase == "Failed" and err == "Short_Batch" and not(mayCommit)))
      .then(apply(CL))

  run collision_run =
    init
      .then(apply(BG))
      .then(apply(PT))
      .then(apply(SL))
      .then(apply({ ...CM, ok: false }))
      .then(check(phase == "Failed" and err == "Collision" and not(committed) and stageExists))
      .then(apply(CL))
      .then(check(not(stageExists)))

  run residue_run =
    init
      .then(apply(BG))
      .then(apply(PT))
      .then(apply({ ...SL, ok: false }))
      .then(apply({ ...CL, ok: false }))
      .then(check(phase == "Failed" and err == "Seal_Failed" and stageExists))
      .then(apply(CM))
      .then(check(not(committed) and err == "Seal_Failed"))

  run late_report_run =
    init
      .then(apply(BG))
      .then(apply(PT))
      .then(apply(SL))
      .then(apply(CM))
      .then(apply(CF))
      .then(apply({ ...RP, ok: false }))
      .then(check(committed and phase == "Reported" and err == "Report_Failed"))
      .then(apply(CL))
      .then(apply(CM))
      .then(check(err == "Report_Failed"))

  run unconfirmed_run =
    init
      .then(apply(BG))
      .then(apply(PT))
      .then(apply(SL))
      .then(apply(CM))
      .then(apply({ ...CF, ok: false }))
      .then(check(committed and err == "Unconfirmed"))
      .then(apply(RP))
      .then(check(phase == "Reported" and err == "Unconfirmed"))

  run too_many_run =
    init
      .then(apply({ ...BG, parts: 1001 }))
      .then(check(phase == "Failed" and err == "Too_Many" and not(stageExists)))
      .then(apply(PT))
      .then(apply(CL))
      .then(check(err == "Too_Many" and not(committed)))
}
