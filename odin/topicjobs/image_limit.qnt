// Bounded byte-budget model for the 16 MiB topic-jobs image limit.
// Two competing subjects share one image of capacity CAP_BYTES.
// Opening Mark protects Marked-Claimed (P) and Dispatched (D) items across
// all subjects so every exposed attempt can record its terminal evidence.
module topic_jobs_image_limit {
  pure val CAP_BYTES = 20
  pure val CLOSE_COST = 1
  pure val REFUSE_COST = 2
  pure val DISP_COST = 3
  pure val FINISH_COST = 2
  pure val MARK_RESERVE = DISP_COST + FINISH_COST // 5 >= max(CLOSE_COST, REFUSE_COST, DISP_COST + FINISH_COST)

  // Per-subject active attempt state:
  //   "Idle"       -> no protected work (reserve 0, pending 0)
  //   "Claimed"    -> unmarked claim (reserve 0, pending 0)
  //   "Marked"     -> claim with offer_started=true (reserve MARK_RESERVE, pending 2)
  //   "Dispatched" -> published attempt (reserve FINISH_COST, pending 1)
  var bytes: int
  var s0: str
  var s1: str
  var lastOp: str
  var lastFailed: bool

  pure def itemReserve(st: str): int =
    if (st == "Marked") MARK_RESERVE
    else if (st == "Dispatched") FINISH_COST
    else 0

  pure def itemPending(st: str): int =
    if (st == "Marked") 2
    else if (st == "Dispatched") 1
    else 0

  pure def totalReserve(a: str, b: str): int = itemReserve(a) + itemReserve(b)
  pure def totalPending(a: str, b: str): int = itemPending(a) + itemPending(b)
  pure def covered(m: int, a: str, b: str): bool = m + totalReserve(a, b) <= CAP_BYTES

  pure def commitAllowed(beforeA: str, beforeB: str, afterM: int, afterA: str, afterB: str, markOnly: bool): bool =
    if (afterM > CAP_BYTES) false
    else if (markOnly) true
    else covered(afterM, afterA, afterB) or totalPending(afterA, afterB) < totalPending(beforeA, beforeB)

  action init = all {
    bytes' = 10,
    s0' = "Claimed",
    s1' = "Claimed",
    lastOp' = "init",
    lastFailed' = false,
  }

  // Legacy image already over the conservative reserve: 17 bytes + 1 Marked (5) = 22 > 20.
  action init_legacy = all {
    bytes' = 17,
    s0' = "Marked",
    s1' = "Claimed",
    lastOp' = "init_legacy",
    lastFailed' = false,
  }

  action applyCommit(op: str, nextM: int, next0: str, next1: str, markOnly: bool): bool = {
    val ok = commitAllowed(s0, s1, nextM, next0, next1, markOnly)
    if (ok) all {
      bytes' = nextM, s0' = next0, s1' = next1, lastOp' = op, lastFailed' = false
    } else all {
      bytes' = bytes, s0' = s0, s1' = s1, lastOp' = op, lastFailed' = true
    }
  }

  action offerOpen(subj: int, markOnly: bool): bool = {
    val st = if (subj == 0) s0 else s1
    val next0 = if (subj == 0) "Marked" else s0
    val next1 = if (subj == 1) "Marked" else s1
    all {
      st == "Claimed",
      // Opening Mark always checks coverage (even in markOnly mode).
      if (covered(bytes, next0, next1)) all {
        bytes' = bytes, s0' = next0, s1' = next1, lastOp' = "offer_open", lastFailed' = false
      } else all {
        bytes' = bytes, s0' = s0, s1' = s1, lastOp' = "offer_open", lastFailed' = true
      }
    }
  }

  action offerClose(subj: int, markOnly: bool): bool = {
    val st = if (subj == 0) s0 else s1
    val next0 = if (subj == 0) "Claimed" else s0
    val next1 = if (subj == 1) "Claimed" else s1
    all { st == "Marked", applyCommit("offer_close", bytes + CLOSE_COST, next0, next1, markOnly) }
  }

  action refuseOffer(subj: int, markOnly: bool): bool = {
    val st = if (subj == 0) s0 else s1
    val next0 = if (subj == 0) "Idle" else s0
    val next1 = if (subj == 1) "Idle" else s1
    all { st == "Marked", applyCommit("refuse_offer", bytes + REFUSE_COST, next0, next1, markOnly) }
  }

  action dispatchItem(subj: int, markOnly: bool): bool = {
    val st = if (subj == 0) s0 else s1
    val next0 = if (subj == 0) "Dispatched" else s0
    val next1 = if (subj == 1) "Dispatched" else s1
    all { st == "Marked", applyCommit("dispatch", bytes + DISP_COST, next0, next1, markOnly) }
  }

  action finishItem(subj: int, markOnly: bool): bool = {
    val st = if (subj == 0) s0 else s1
    val next0 = if (subj == 0) "Idle" else s0
    val next1 = if (subj == 1) "Idle" else s1
    all { st == "Dispatched", applyCommit("finish", bytes + FINISH_COST, next0, next1, markOnly) }
  }

  action reconcileCombined(subj: int, markOnly: bool): bool = {
    val st = if (subj == 0) s0 else s1
    val next0 = if (subj == 0) "Idle" else s0
    val next1 = if (subj == 1) "Idle" else s1
    all { st == "Marked", applyCommit("reconcile_combined", bytes + DISP_COST + FINISH_COST, next0, next1, markOnly) }
  }

  action unrelatedWrite(delta: int, markOnly: bool): bool =
    applyCommit("unrelated_write", bytes + delta, s0, s1, markOnly)

  action stepWith(markOnly: bool): bool = {
    nondet subj = 0.to(1).oneOf()
    any {
      offerOpen(subj, markOnly),
      offerClose(subj, markOnly),
      refuseOffer(subj, markOnly),
      dispatchItem(subj, markOnly),
      finishItem(subj, markOnly),
      reconcileCombined(subj, markOnly),
      {
        nondet delta = Set(1, 2, 3).oneOf()
        unrelatedWrite(delta, markOnly)
      },
    }
  }

  action step = stepWith(false)
  action step_mark_only = stepWith(true)

  val safe =
    bytes <= CAP_BYTES and
    covered(bytes, s0, s1) and
    (s0 == "Marked" implies bytes + MARK_RESERVE <= CAP_BYTES) and
    (s0 == "Dispatched" implies bytes + FINISH_COST <= CAP_BYTES) and
    (s1 == "Marked" implies bytes + MARK_RESERVE <= CAP_BYTES) and
    (s1 == "Dispatched" implies bytes + FINISH_COST <= CAP_BYTES)

  val legacy_safe =
    bytes <= CAP_BYTES and
    (lastOp == "offer_open" and not(lastFailed) implies covered(bytes, s0, s1)) and
    (lastOp == "unrelated_write" and not(lastFailed) implies covered(bytes, s0, s1))

  run exact_fit_run = init
    .then(offerOpen(0, false)).expect(not(lastFailed) and bytes == 10 and covered(bytes, s0, s1))
    .then(offerOpen(1, false)).expect(not(lastFailed) and bytes + totalReserve(s0, s1) == CAP_BYTES)
    .then(unrelatedWrite(1, false)).expect(lastFailed and bytes == 10)
    .then(dispatchItem(0, false)).expect(not(lastFailed) and bytes == 13 and safe)
    .then(finishItem(0, false)).expect(not(lastFailed) and bytes == 15 and safe)
    .then(reconcileCombined(1, false)).expect(not(lastFailed) and bytes == 20 and safe)

  run busy_close_reopen_run = init
    .then(offerOpen(0, false)).expect(not(lastFailed))
    .then(offerClose(0, false)).expect(not(lastFailed) and bytes == 11 and s0 == "Claimed")
    .then(unrelatedWrite(3, false)).expect(not(lastFailed) and bytes == 14)
    .then(offerOpen(0, false)).expect(not(lastFailed) and bytes + totalReserve(s0, s1) == 19)
    .then(unrelatedWrite(2, false)).expect(lastFailed and bytes == 14)
    .then(refuseOffer(0, false)).expect(not(lastFailed) and bytes == 16 and s0 == "Idle" and safe)

  run legacy_deficit_run = init_legacy
    .expect(not(covered(bytes, s0, s1)) and legacy_safe)
    .then(unrelatedWrite(1, false)).expect(lastFailed and bytes == 17)
    .then(offerOpen(1, false)).expect(lastFailed and s1 == "Claimed")
    .then(refuseOffer(0, false)).expect(not(lastFailed) and bytes == 19 and covered(bytes, s0, s1) and safe)
}
