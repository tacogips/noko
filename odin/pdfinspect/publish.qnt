// Quint model of the publication decision of `noko pdf extract-*`
// (docs/migration/noko-pdf-inspection.md, Proof and integration gates).
//
// Written from the design, independently of decision.odin. One operation per
// step. The post-state records the input of the step, so every state of a
// trace carries the op and its inputs from init onward. The replay feeds only
// those inputs to the production `pub_step` and compares the phase, the
// remaining budget, the counts, the permission to rename, the committed flag
// and the error with the model after init and after every step.
//
// Out of model scope (package tests and real filesystem tests cover them):
// descriptors, paths, byte contents, JSON, the decoder and allocation.
module publish {
  type Inp = { op: str, used: int, files: int, bytes: int, ok: bool }

  val CAP: int = 16777216
  val MAXF: int = 256
  val U64MAX: int = 18446744073709551615

  val INP0: Inp = { op: "init", used: 0, files: 0, bytes: 0, ok: false }

  var inp: Inp
  var phase: str
  var err: str
  var remaining: int
  var files: int
  var staged: int
  var verified: int
  var mayRename: bool
  var committed: bool

  action init = all {
    inp' = INP0,
    phase' = "Start",
    err' = "None",
    remaining' = CAP,
    files' = 0,
    staged' = 0,
    verified' = 0,
    mayRename' = false,
    committed' = false,
  }

  // A refusal before or after commit. A commit is never undone here.
  action failWith(i: Inp, e: str): bool = all {
    inp' = i,
    phase' = "Failed",
    err' = e,
    remaining' = remaining,
    files' = files,
    staged' = staged,
    verified' = verified,
    mayRename' = false,
    committed' = committed,
  }

  action admitOp(i: Inp): bool =
    if (phase != "Start") failWith(i, "Order")
    else if (i.files == 0) failWith(i, "Empty")
    else if (i.files > MAXF or i.used > CAP or i.bytes > CAP - i.used) failWith(i, "Budget")
    else all {
      inp' = i,
      phase' = "Admitted",
      err' = err,
      remaining' = CAP - i.used - i.bytes,
      files' = i.files,
      staged' = staged,
      verified' = verified,
      mayRename' = mayRename,
      committed' = committed,
    }

  action grantOp(i: Inp): bool =
    if (phase != "Admitted") failWith(i, "Order")
    else if (not(i.ok)) failWith(i, "Grant_Denied")
    else all {
      inp' = i,
      phase' = "Granted",
      err' = err,
      remaining' = remaining,
      files' = files,
      staged' = staged,
      verified' = verified,
      mayRename' = mayRename,
      committed' = committed,
    }

  action stageOp(i: Inp): bool =
    if (phase != "Granted") failWith(i, "Order")
    else if (i.files != files) failWith(i, "Missing_File")
    else all {
      inp' = i,
      phase' = "Staged",
      err' = err,
      remaining' = remaining,
      files' = files,
      staged' = i.files,
      verified' = verified,
      mayRename' = mayRename,
      committed' = committed,
    }

  action verifyOp(i: Inp): bool =
    if (phase != "Staged") failWith(i, "Order")
    else if (i.files != files) failWith(i, "Missing_File")
    else if (not(i.ok)) failWith(i, "Byte_Mismatch")
    else all {
      inp' = i,
      phase' = "Verified",
      err' = err,
      remaining' = remaining,
      files' = files,
      staged' = staged,
      verified' = i.files,
      mayRename' = true,
      committed' = committed,
    }

  action renameOp(i: Inp): bool =
    if (phase != "Verified" or not(mayRename)) failWith(i, "Order")
    else if (not(i.ok)) failWith(i, "Collision")
    else all {
      inp' = i,
      phase' = "Committed",
      err' = err,
      remaining' = remaining,
      files' = files,
      staged' = staged,
      verified' = verified,
      mayRename' = false,
      committed' = true,
    }

  action reportOp(i: Inp): bool =
    if (phase != "Committed") failWith(i, "Order")
    else all {
      inp' = i,
      phase' = "Reported",
      err' = if (i.ok) err else "Report_Failed",
      remaining' = remaining,
      files' = files,
      staged' = staged,
      verified' = verified,
      mayRename' = mayRename,
      committed' = committed,
    }

  // After the end only the first error is kept.
  action afterEnd(i: Inp): bool = all {
    inp' = i,
    phase' = phase,
    err' = if (err == "None") "Order" else err,
    remaining' = remaining,
    files' = files,
    staged' = staged,
    verified' = verified,
    mayRename' = mayRename,
    committed' = committed,
  }

  action apply(i: Inp): bool =
    if (phase == "Failed" or phase == "Reported") afterEnd(i)
    else if (i.op == "Admit") admitOp(i)
    else if (i.op == "Grant") grantOp(i)
    else if (i.op == "Stage") stageOp(i)
    else if (i.op == "Verify") verifyOp(i)
    else if (i.op == "Rename") renameOp(i)
    else if (i.op == "Report") reportOp(i)
    else failWith(i, "Order")

  // A check changes nothing. It is recorded as the op "check" so the replay
  // treats it as a no-op and still compares the production state with the model.
  action check(c: bool): bool = all {
    c,
    inp' = { ...inp, op: "check" },
    phase' = phase, err' = err, remaining' = remaining, files' = files,
    staged' = staged, verified' = verified, mayRename' = mayRename, committed' = committed,
  }

  // --- simulation ---------------------------------------------------------------------

  action step = {
    nondet op = Set("Admit", "Grant", "Stage", "Verify", "Rename", "Report", "Bogus").oneOf()
    nondet used = Set(0, 5, 16777216, 16777217, U64MAX).oneOf()
    nondet n = Set(0, 1, 2, 256, 257).oneOf()
    nondet b = Set(0, 100, 16777216, 16777217, U64MAX).oneOf()
    nondet ok = Set(false, true).oneOf()
    apply({ op: op, used: used, files: n, bytes: b, ok: ok })
  }

  // --- invariant, written from the design statements -------------------------------------

  val safe = and {
    remaining >= 0,
    remaining <= CAP,
    // Permission to rename needs a nonempty complete verified batch with no error.
    not(mayRename) or (and {
      phase == "Verified",
      err == "None",
      files >= 1,
      files <= MAXF,
      staged == files,
      verified == files,
    }),
    // A commit needs the same complete batch, and only a permitted rename makes one.
    not(committed) or (and { files >= 1, staged == files, verified == files }),
    // Failures that precede the commit never coexist with one.
    not(err == "Budget" or err == "Empty" or err == "Grant_Denied" or err == "Missing_File"
        or err == "Byte_Mismatch" or err == "Collision") or not(committed),
    // A reporting failure only follows a commit and keeps it.
    err != "Report_Failed" or committed,
    phase != "Reported" or committed,
    phase != "Start" or (and { not(committed), not(mayRename), files == 0, staged == 0, verified == 0 }),
    phase != "Committed" or (and { committed, not(mayRename) }),
  }

  // --- named witnesses; the replay checks every state of every trace ---------------------------

  val ADM: Inp = { op: "Admit", used: 0, files: 2, bytes: 100, ok: false }
  val GR: Inp = { op: "Grant", used: 0, files: 0, bytes: 0, ok: true }
  val ST: Inp = { op: "Stage", used: 0, files: 2, bytes: 0, ok: false }
  val VF: Inp = { op: "Verify", used: 0, files: 2, bytes: 0, ok: true }
  val RN: Inp = { op: "Rename", used: 0, files: 0, bytes: 0, ok: true }
  val RP: Inp = { op: "Report", used: 0, files: 0, bytes: 0, ok: true }

  run success_run =
    init
      .then(apply(ADM))
      .then(apply(GR))
      .then(apply(ST))
      .then(apply(VF))
      .then(check(mayRename and not(committed)))
      .then(apply(RN))
      .then(apply(RP))
      .then(check(committed and phase == "Reported" and err == "None" and remaining == CAP - 100))

  // The batch uses the budget exactly. One byte more is refused in budget_over_run.
  run equality_run =
    init
      .then(apply({ ...ADM, bytes: CAP }))
      .then(check(phase == "Admitted" and remaining == 0))
      .then(apply(GR))
      .then(apply(ST))
      .then(apply(VF))
      .then(apply(RN))
      .then(check(committed and err == "None"))

  run budget_over_run =
    init
      .then(apply({ ...ADM, bytes: CAP + 1 }))
      .then(check(phase == "Failed" and err == "Budget" and not(committed) and not(mayRename)))

  // used + bytes wraps a 64-bit counter to 4, which a wrapping check would accept.
  run overflow_run =
    init
      .then(apply({ ...ADM, used: 5, bytes: U64MAX }))
      .then(check(phase == "Failed" and err == "Budget" and remaining == CAP and not(committed)))
      .then(apply(GR))
      .then(check(phase == "Failed" and err == "Budget"))

  run denied_grant_run =
    init
      .then(apply(ADM))
      .then(apply({ ...GR, ok: false }))
      .then(check(phase == "Failed" and err == "Grant_Denied" and not(committed)))

  run missing_file_run =
    init
      .then(apply(ADM))
      .then(apply(GR))
      .then(apply({ ...ST, files: 1 }))
      .then(check(phase == "Failed" and err == "Missing_File" and not(mayRename)))

  run byte_mismatch_run =
    init
      .then(apply(ADM))
      .then(apply(GR))
      .then(apply(ST))
      .then(apply({ ...VF, ok: false }))
      .then(check(phase == "Failed" and err == "Byte_Mismatch" and not(mayRename) and not(committed)))
      .then(apply(RN))
      .then(check(not(committed) and err == "Byte_Mismatch"))

  run collision_run =
    init
      .then(apply(ADM))
      .then(apply(GR))
      .then(apply(ST))
      .then(apply(VF))
      .then(apply({ ...RN, ok: false }))
      .then(check(phase == "Failed" and err == "Collision" and not(committed) and not(mayRename)))

  run late_report_failure_run =
    init
      .then(apply(ADM))
      .then(apply(GR))
      .then(apply(ST))
      .then(apply(VF))
      .then(apply(RN))
      .then(apply({ ...RP, ok: false }))
      .then(check(committed and phase == "Reported" and err == "Report_Failed"))
}
