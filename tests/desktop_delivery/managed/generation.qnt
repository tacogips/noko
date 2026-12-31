// A managed cut may publish authority only for the independently approved
// receipt, with the original images and the same live owner. Neither a
// refusal nor shutdown can erase an effect or refresh the frozen approval.
module generation {
  type Session = {
    installed: int, pin: int, owner: int, phase: int, life: int, route: int,
    drift: int, lost: bool, fenced: bool, reconciled: bool, fresh: bool,
    attached: bool, childStarted: bool
  }
  type Event = {
    op: str, arg: int, input: int, observed: int, decision: str, contract: bool
  }
  var s: Session
  var last: Event

  // Receipt references: absent, A, B over A, A over B, absent after removal.
  // The reference is an immutable key for the exact approved state and
  // original identity tuple. In particular 1 and 3 have the same bundle pin.
  pure def current(receipt: int): int =
    if (receipt == 1 or receipt == 3) 1 else if (receipt == 2) 2 else 0
  pure def previous(receipt: int): int =
    if (receipt == 2) 1 else if (receipt == 3) 2 else 0
  pure val initial: Session = {
    installed: 0, pin: 0, owner: 0, phase: 0, life: 0, route: 0,
    drift: 0, lost: false, fenced: false, reconciled: false, fresh: false,
    attached: false, childStarted: false
  }
  action init = all {
    s' = initial,
    last' = { op: "init", arg: 0, input: 0, observed: 0, decision: "None", contract: true }
  }

  // Life: available, held, stopping (possibly NOT_STOPPED), physically joined
  // but fenced. Phase is a prefix of the successful cuts in this incarnation.
  // These are cumulative 0/1 effect counters for one representative request.
  pure def matchEffect(x: Session, catalog: bool, effect: str): bool =
    if (effect == "Exec") x.phase >= 2
    else if (effect == "Election") x.phase >= 4
    else if (effect == "Sibling") x.phase >= 5
    else if (effect == "Selection") x.phase >= 6
    else if (effect == "Reservation") catalog
    else if (effect == "Pending") x.phase >= 8
    else if (effect == "Slot") x.phase >= 9
    else if (effect == "Spawn") x.phase >= 10
    else if (effect == "Intent") x.phase >= 11
    else if (effect == "IntentBytes") x.phase >= 12
    else if (effect == "IntentSent") x.phase >= 13
    else if (effect == "Prepared") x.phase >= 14
    else if (effect == "PreparedBytes") x.phase >= 15
    else if (effect == "PreparedSent") x.phase >= 16
    else if (effect == "Start") x.phase >= 17
    else if (effect == "StartBytes") x.phase >= 18
    else if (effect == "StartSent") x.phase >= 19
    else x.childStarted

  pure def effects(x: Session): Set[str] = {
    val catalog = x.route == 1 and x.phase >= 7
    Set("Exec", "Election", "Sibling", "Selection", "Reservation", "Pending",
        "Slot", "Spawn", "Intent", "IntentBytes", "IntentSent", "Prepared",
        "PreparedBytes", "PreparedSent", "Start", "StartBytes", "StartSent",
        "ChildStart").filter(effect => matchEffect(x, catalog, effect))
  }

  // The event contract is computed from the pre-state, outside the decision
  // branch's guard. The model checker never uses the mutable comparison skip
  // in this contract. Retain only this edge verdict, not a second state history.
  pure def available(x: Session): bool =
    x.life == 0 and ((not(x.fenced) and not(x.lost)) or x.reconciled)

  action record(op: str, arg: int, input: int, observed: int, decision: str,
                after: Session, authorized: bool): bool = {
    val freeze = (op == "approve" or op == "approveUnreviewed") and decision == "Approved"
    val keepPin = after.pin == s.pin and after.owner == s.owner
    val keepEffects = after.phase == s.phase and after.route == s.route
      and after.childStarted == s.childStarted
    val keepPrefix = after.phase >= s.phase and
      (s.route == 0 or after.route == s.route) and (not(s.childStarted) or after.childStarted)
    all {
      s' = after,
      last' = {
        op: op, arg: arg, input: input, observed: observed, decision: decision,
        contract: authorized and (freeze or (keepPin and keepPrefix))
          and ((decision != "Refused" and decision != "Indeterminate") or keepEffects)
          and (s.life == 0 or (not(freeze) and after.installed == s.installed))
          and (not(s.fenced) or after.fenced or freeze)
          and (not(s.lost) or after.lost or freeze)
      }
    }
  }

  // Codes are independent equality/validity observations. Zero means all
  // comparisons at that cut matched. Each nonzero value represents one
  // failed comparison with the other applicable comparisons matching.
  pure def accepted(observed: int, omitted: int): bool =
    observed == 0 or observed == omitted

  pure def approvalFault(x: Session, wanted: int, fault: int): int =
    if (fault != 0) fault
    else if (x.drift != 0) x.drift
    else if (current(x.installed) == 0) 2
    else if (current(wanted) != current(x.installed)) 3
    else if (wanted != x.installed) 5
    else 0

  action approve(who: int, wanted: int, fault: int, omitted: int): bool = {
    val seen = approvalFault(s, wanted, fault)
    val ok = available(s) and accepted(seen, omitted)
    record(if (fault == 1) "approveUnreviewed" else "approve", who, wanted, seen,
      if (ok) "Approved" else "Refused",
      if (ok) initial.with("installed", s.installed).with("pin", wanted)
        .with("owner", who).with("phase", 1).with("life", 1)
        .with("fresh", s.reconciled and s.owner != who)
      else s,
      not(ok) or (s.life == 0 and (not(s.fenced) or s.reconciled) and seen == 0 and wanted == s.installed
        and current(s.installed) != 0 and (who == 1 or who == 2)))
  }

  pure def cut(phase: int): str =
    if (phase == 1) "exec"
    else if (phase == 2) "challenge"
    else if (phase == 3) "elect"
    else if (phase == 4) "firstSibling"
    else if (phase == 5) "beforeSelection"
    else if (phase == 6) "catalogBeforeReserve"
    else if (phase == 7) "enqueue"
    else if (phase == 8) "beforeSlot"
    else if (phase == 9) "beforeSpawn"
    else if (phase == 10) "queueIntent"
    else if (phase == 11 or phase == 12) "flushIntent"
    else if (phase == 13) "queuePreparedAck"
    else if (phase == 14 or phase == 15) "flushPreparedAck"
    else if (phase == 16) "queueStartAck"
    else "flushStartAck"

  pure def flush(phase: int): bool =
    Set(11, 12, 14, 15, 17, 18).contains(phase)

  // arg is the election outcome (0 Elected, 1 Attached, 2 Refused),
  // the selection route (1 Catalog, 2 reviewed Source), or the write
  // outcome (0 first partial, 1 complete, 2 would block, 3 IO failure).
  pure def nextPhase(phase: int, arg: int): int =
    if (phase == 5 and arg == 2) 7
    else if (flush(phase) and arg == 0)
      (if (Set(11, 14, 17).contains(phase)) phase + 1 else phase)
    else if (flush(phase) and arg == 1)
      (if (Set(11, 14, 17).contains(phase)) phase + 2 else phase + 1)
    else if (flush(phase)) phase
    else phase + 1

  pure def inputFault(phase: int, fault: int): bool =
    if (Set(1, 3, 4, 5, 6, 8, 9).contains(phase)
      and Set(2, 3, 4, 5, 6, 7, 8, 9, 10, 18, 20, 21, 22, 23, 24,
        25, 26, 27, 28, 29, 30, 34, 37, 40, 41, 42, 43).contains(fault)) true
    else if (phase == 2) Set(7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19,
      30, 31, 34, 38, 39).contains(fault)
    else if (phase == 4) Set(32, 33).contains(fault)
    else if (phase == 7) fault == 35
    else if (phase == 9) fault == 36
    else if (phase >= 10) Set(25, 28, 36).contains(fault)
    else false

  pure def stopping(x: Session, fence: bool): Session =
    x.with("life", 2).with("fenced", x.fenced or fence)

  action advance(arg: int, fault: int, omitted: int): bool = {
    val seen = if (s.lost) 19 else if (s.drift != 0) s.drift else fault
    val live = s.life == 1 and not(s.fenced)
    val passes = live and s.pin != 0 and accepted(seen, omitted)
    val electRefused = s.phase == 3 and arg == 2
    val attached = passes and s.phase == 3 and arg == 1
    val ioFailed = flush(s.phase) and arg == 3
    val ok = passes and not(electRefused) and not(attached) and not(ioFailed)
    val outcome = if (attached) "Attached"
      else if (not(ok)) (if (s.phase >= 12) "Indeterminate" else "Refused")
      else if (flush(s.phase) and arg == 0) "Partial"
      else if (flush(s.phase) and arg == 2) "WouldBlock" else "Accepted"
    all {
      s.phase >= 1, s.phase < 19,
      s.life == 1 or s.life == 2,
      fault == 0 or inputFault(s.phase, fault),
      if (s.phase == 3) Set(0, 1, 2).contains(arg)
      else if (s.phase == 5) Set(1, 2).contains(arg)
      else if (flush(s.phase)) Set(0, 1, 2, 3).contains(arg)
      else arg == 0,
      record(cut(s.phase), arg, fault, seen, outcome,
        if (attached) stopping(s, true).with("attached", true)
        else if (ok) s.with("phase", nextPhase(s.phase, arg))
          .with("route", if (s.phase == 5) arg else s.route)
        else stopping(s, seen != 0 or (live and ioFailed)),
        not(ok or attached) or (live and not(s.lost) and seen == 0
          and current(s.pin) != 0 and s.pin == s.installed and s.owner != 0))
    }
  }

  pure val physicalFaults = Set(2, 3, 4, 5, 6, 7, 8, 9, 10, 18, 20, 21, 22,
    23, 24, 25, 26, 27, 28, 29, 31, 34, 37, 40, 41, 42, 43)

  // A persistent physical change remains unequal to the original pin,
  // including an A-to-B-to-A name restoration with changed metadata.
  // Other independent failures can be injected directly at consuming cuts.
  action disturb(fault: int): bool = all {
    s.life != 3, s.drift == 0, physicalFaults.contains(fault),
    record("disturb", fault, 0, fault, "Changed", s.with("drift", fault), true)
  }

  // Restoring the same named bytes cannot erase the metadata change
  // observed against the originally held descriptor.
  action restoreNames: bool = {
    val app = Set(23, 24).contains(s.drift)
    val cli = Set(26, 27).contains(s.drift)
    val seen = if (app) 25 else 28
    all {
      s.life != 3, app or cli,
      record("restoreNames", s.drift, 0, seen, "Changed", s.with("drift", seen), true)
    }
  }

  action loseOwner: bool = all {
    s.life == 1 or s.life == 2, not(s.lost),
    record("loseOwner", 0, 0, 19, "Fenced", stopping(s, true).with("lost", true), true)
  }

  action drain: bool = all {
    s.life == 1,
    record("drain", 0, 0, 0, "Stopping", stopping(s, false), true)
  }

  // A completed frame may be acted on or observed after the parent fences;
  // the grant itself must already have gone out at phase 19.
  action observeChildStart: bool = all {
    s.phase >= 10, s.life == 1 or s.life == 2, not(s.childStarted),
    record("observeStart", 0, 0, 0, if (s.phase == 19) "Started" else "Refused",
      if (s.phase == 19) s.with("childStarted", true) else s, true)
  }

  action finish(how: int): bool = {
    val clean = how == 1 and not(s.fenced) and not(s.lost) and not(s.attached)
      and s.drift == 0
    all {
      s.life == 2, Set(0, 1, 2, 3).contains(how),
      record("join", how, 0, s.drift,
        if (how == 0) "NotStopped" else if (clean) "Joined" else "ReconcileRequired",
        if (how == 0) stopping(s, true)
        else s.with("life", if (clean) 0 else 3).with("fenced", not(clean)),
        not(clean) or (how == 1 and not(s.attached) and not(s.lost)))
    }
  }

  // A fresh, explicit reconciliation is allowed only after physical join
  // (or idle inspection). It grants no authority and leaves the old pin.
  action reconcile(reviewed: bool, incumbentGone: bool): bool = {
    val ok = reviewed and (not(s.attached) or incumbentGone)
      and (s.life == 3 or (s.life == 0 and s.drift != 0))
    record("reconcile", if (reviewed) 1 else 0, if (incumbentGone) 1 else 0, s.drift,
      if (ok) "Reconciled" else "Refused",
      if (ok) s.with("life", 0).with("drift", 0).with("reconciled", s.pin != 0)
      else s,
      not(ok) or ((s.life == 3 or s.life == 0) and (not(s.attached) or incumbentGone)))
  }

  action deliver(write: bool): bool = {
    val ok = available(s) and s.drift == 0
      and (write or s.installed < 4)
    record(if (write) "inputWrite" else "install", s.installed, 0, s.drift,
      if (ok) "Accepted" else "Refused",
      if (ok and not(write)) s.with("installed", s.installed + 1) else s,
      not(ok) or (s.life == 0 and (not(s.fenced) or s.reconciled)))
  }

  // An independently resolved managed or ambiguous entry without the owner
  // handoff can attempt startup, but it cannot enter election.
  action untrustedEntry: bool =
    record("untrustedEntry", 0, 0, 39, "Refused", s, true)

  // One argument per interleavable event. No bundled multi-step schedule in
  // step: substitutions and owner loss can occur between consecutive cuts.
  action step = any {
    deliver(false), deliver(true), untrustedEntry,
    all {
      nondet who = Set(1, 2).oneOf()
      nondet wanted = Set(0, 1, 2, 3).oneOf()
      approve(who, wanted, 0, 0)
    },
    all {
      s.life == 0,
      approve(1, s.installed, 1, 0)
    },
    all {
      nondet arg = Set(0, 1, 2, 3).oneOf()
      advance(arg, 0, 0)
    },
    all {
      s.life == 1, s.drift == 0,
      nondet fault = 2.to(43).oneOf()
      inputFault(s.phase, fault),
      advance(if (flush(s.phase)) 1 else 0, fault, 0)
    },
    all {
      nondet fault = physicalFaults.oneOf()
      disturb(fault)
    },
    restoreNames, loseOwner, drain, observeChildStart,
    all {
      nondet how = Set(0, 1, 2, 3).oneOf()
      finish(how)
    },
    reconcile(true, true), reconcile(false, false), all { s.attached, reconcile(true, false) }
  }

  val safe = and {
    last.contract,
    (s.life == 0 or s.life == 3 or s.phase > 0),
    (not(s.lost) or s.fenced),
    (not(s.attached) or (s.phase == 3 and s.life != 1)),
    (not(s.childStarted) or s.phase == 19),
    (not(s.phase == 19) or matchEffect(s, false, "IntentSent"))
  }

  val approvedStart = s.phase == 19 and s.childStarted and s.pin != 0
  val mixedFirstRefusal = last.op == "firstSibling" and last.observed == 27
    and last.decision == "Refused" and s.phase == 4 and s.fenced
  val appOnlyReplacementRefusal = last.op == "firstSibling" and last.observed == 23
    and last.decision == "Refused" and s.phase == 4 and s.fenced
  val queuedCliReplacementRefusal = last.op == "beforeSlot" and last.observed == 26
    and last.decision == "Refused" and s.phase == 8 and s.fenced
  val staleRollbackRefusal = last.op == "approve" and s.installed == 3 and last.input == 1
    and current(s.installed) == current(last.input) and previous(s.installed) != previous(last.input)
    and last.observed == 5 and last.decision == "Refused"
  val lostOwnerFence = s.lost and s.fenced and s.phase == 18 and last.op == "flushStartAck"
    and last.decision == "Indeterminate" and not(s.childStarted)
  val freshRestart = s.fresh and approvedStart and s.owner == 2 and s.pin == 2

  val noApprovedStart = not(approvedStart)
  val noMixedFirstRefusal = not(mixedFirstRefusal)
  val noAppOnlyReplacementRefusal = not(appOnlyReplacementRefusal)
  val noQueuedCliReplacementRefusal = not(queuedCliReplacementRefusal)
  val noStaleRollbackRefusal = not(staleRollbackRefusal)
  val noLostOwnerFence = not(lostOwnerFence)
  val noFreshRestart = not(freshRestart)

  action advanceExact = advance(0, 0, 0)
  action fullWrite = advance(1, 0, 0)
  action installedA = init.then(deliver(false))
  action electedA = installedA.then(approve(1, 1, 0, 0)).then(advanceExact).then(advanceExact).then(advanceExact)
  action queuedA = electedA.then(advanceExact).then(advance(1, 0, 0)).then(advanceExact).then(advanceExact)
  action atStartQueue = advanceExact.then(advanceExact).then(advanceExact).then(fullWrite).then(advanceExact).then(fullWrite)
  action startFromQueue = atStartQueue.then(advanceExact).then(fullWrite).then(observeChildStart)

  run approved_start_run = queuedA.then(startFromQueue).expect(safe and approvedStart)
  run mixed_first_refusal_run = electedA.then(disturb(27)).then(advanceExact).expect(safe and mixedFirstRefusal)
  run app_only_replacement_refusal_run =
    electedA.then(disturb(23)).then(advanceExact).expect(safe and appOnlyReplacementRefusal)
  run restored_cli_name_refusal_run = electedA.then(disturb(27)).then(restoreNames)
    .then(advanceExact).expect(safe and s.fenced and s.phase == 4 and last.observed == 28)
  run queued_cli_replacement_refusal_run =
    queuedA.then(disturb(26)).then(advanceExact).expect(safe and queuedCliReplacementRefusal)
  run stale_rollback_refusal_run = electedA.then(drain).then(finish(1))
    .then(deliver(false)).then(deliver(false)).then(approve(1, 1, 0, 0))
    .expect(safe and staleRollbackRefusal)
  run lost_owner_fence_run = queuedA.then(atStartQueue).then(advanceExact).then(advance(0, 0, 0))
    .then(loseOwner).then(fullWrite).expect(safe and lostOwnerFence)
  run fresh_restart_run = electedA.then(loseOwner).then(finish(2)).then(reconcile(true, true))
    .then(deliver(false)).then(approve(2, 2, 0, 0)).then(advanceExact).then(advanceExact).then(advanceExact)
    .then(advanceExact).then(advance(2, 0, 0)).then(advanceExact).then(startFromQueue)
    .expect(safe and freshRestart)
  run attached_denies_jobs_run = installedA.then(approve(1, 1, 0, 0)).then(advanceExact).then(advanceExact)
    .then(advance(1, 0, 0)).expect(safe and s.attached and last.decision == "Attached")
    .then(deliver(false)).expect(safe and s.installed == 1 and last.decision == "Refused")
    .then(finish(1)).expect(safe and s.life == 3 and s.fenced)
    .then(reconcile(true, false)).expect(safe and s.life == 3 and last.decision == "Refused")
  run unconfirmed_join_run = queuedA.then(drain).then(finish(0)).then(reconcile(true, true))
    .expect(safe and last.decision == "Refused" and s.life == 2 and s.phase == 8)
    .then(approve(2, 1, 0, 0)).expect(safe and last.decision == "Refused" and s.owner == 1)
  run delivered_before_loss_run = queuedA.then(atStartQueue).then(advanceExact).then(fullWrite)
    .then(loseOwner).then(observeChildStart).expect(safe and s.lost and s.childStarted)
  run interruption_before_exec_run = installedA.then(approve(1, 1, 0, 0))
    .then(disturb(2)).then(advanceExact).expect(safe and s.fenced and s.phase == 1)
  run equal_pin_sequence_refusal_run = installedA.then(approve(1, 1, 0, 0))
    .then(advance(0, 5, 0)).expect(safe and last.observed == 5 and s.phase == 1 and s.fenced)
  run interrupted_upgrade_old_receipt_run = installedA.then(disturb(2))
    .then(approve(1, 1, 0, 0)).expect(safe and last.decision == "Refused")
    .then(reconcile(true, true)).then(approve(1, 1, 0, 0))
    .expect(safe and s.pin == 1 and last.decision == "Approved")
  run interrupted_upgrade_new_receipt_run = installedA.then(deliver(false)).then(disturb(2))
    .then(approve(1, 2, 0, 0)).expect(safe and last.decision == "Refused")
    .then(reconcile(true, true)).then(approve(1, 1, 0, 0))
    .expect(safe and last.decision == "Refused").then(approve(1, 2, 0, 0))
    .expect(safe and s.pin == 2 and last.decision == "Approved")
  run no_handoff_run = init.then(untrustedEntry)
    .expect(safe and last.decision == "Refused" and effects(s) == Set())

  // Independent controls use an unchanged healthy prefix and omit exactly
  // one check at its consuming cut. A control can neither inherit another
  // omission nor use a reachability witness as its test predicate.
  pure def controlCut(k: int): int =
    if (k == 1) 0
    else if (Set(11, 12, 13, 14, 15, 16, 17, 19, 31, 38, 39).contains(k)) 2
    else if (Set(23, 27, 32, 33).contains(k)) 4
    else if (k == 26) 8
    else if (k == 35) 7
    else if (k == 36) 9
    else 1

  action controlAt(k: int, target: int): bool = any {
    all { s.installed == 0, deliver(false) },
    all {
      s.installed == 1, s.phase == 0,
      approve(1, 1, if (target == 0) k else 0, if (target == 0) k else 0)
    },
    all {
      s.phase > 0, s.phase < target,
      advance(if (s.phase == 5) 2 else if (flush(s.phase) and s.phase != 17) 1 else 0, 0, 0)
    },
    all { s.phase == target, target > 0, advance(if (flush(target)) 1 else 0, k, k) }
  }

  action control(k: int): bool = controlAt(k, controlCut(k))
  action omit_history = control(1)
  action omit_clean = control(2)
  action omit_current = control(3)
  action omit_previous = control(4)
  action omit_state = control(5)
  action omit_receipt = control(6)
  action omit_run = control(7)
  action omit_workspace = control(8)
  action omit_install = control(9)
  action omit_home = control(10)
  action omit_caller = control(11)
  action omit_parent = control(12)
  action omit_child = control(13)
  action omit_frame = control(14)
  action omit_nonce = control(15)
  action omit_deadline = control(16)
  action omit_clock = control(17)
  action omit_lease = control(18)
  action omit_channel = control(19)
  action omit_tree = control(20)
  action omit_contents = control(21)
  action omit_macos = control(22)
  action omit_app_inode = control(23)
  action omit_app_bytes = control(24)
  action omit_app_metadata = control(25)
  action omit_cli_inode = control(26)
  action omit_cli_bytes = control(27)
  action omit_cli_metadata = control(28)
  action omit_members = control(29)
  action omit_cleanup = control(30)
  action omit_app_path = control(31)
  action omit_cli_path = control(32)
  action omit_seal = control(33)
  action omit_original_app = control(34)
  action omit_stamp = control(35)
  action omit_job_time = control(36)
  action omit_original_cli = control(37)
  action omit_classification = control(38)
  action omit_handoff = control(39)
  action omit_sidecar = control(40)
  action omit_storage = control(41)
  action omit_icon = control(42)
  action omit_plist = control(43)
  action omit_pending_app_metadata = controlAt(25, 18)
  action omit_pending_cli_metadata = controlAt(28, 18)
  action omit_pending_job_time = controlAt(36, 18)
  action omit_rollback_state = any {
    all { s.installed < 3, deliver(false) },
    all { s.installed == 3, approve(1, 1, 0, 5) }
  }
}
