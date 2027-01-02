// The window starts after 1636 finished jobs (8180 entries, last ID 9816).
// Only normal init establishes coverage. Legacy init exercises a v1 deficit.
module topic_jobs_capacity {
  type Input = { op: str, subject: int, key: int, grant: int }
  type Binding = {
    active: bool, policy: int, bound: int, generation: int, revoked: bool,
    watermark: int, changeOp: str, changeKey: int, changePolicy: int, changePrior: int
  }
  type Item = {
    subject: int, id: int, request: int, second: int, policy: int, generation: int,
    stage: str, outcome: str, attempt: int, offered: bool, receipt: str, runNumber: int
  }
  type Image = { entries: int, lastId: int, bindings: List[Binding], items: List[Item] }
  type Output = {
    failure: str, resultId: int, changed: bool, debt: int, stable: bool, coveredBefore: bool
  }
  type Decision = { image: Image, failure: str, resultId: int, changed: bool }

  var input: Input
  var image: Image
  var output: Output

  pure val CAP = 12
  pure val BASE_ID = 9816
  pure val REPLAY_RECEIPT = "capacity-trace"

  pure def debt(s: Image): int = s.items.foldl(0, (n, o) =>
    n + (if (o.stage == "Queued") 3 else if (o.stage == "Claimed") 2
         else if (o.stage == "Dispatched") 1 else 0))
  pure def covered(s: Image): bool = s.entries + debt(s) <= CAP
  pure def physical(s: Image): bool =
    0 <= s.entries and s.entries <= CAP and 2 * s.items.length() <= s.entries and
    s.lastId == BASE_ID + s.entries + s.items.length()

  pure val absent: Item = {
    subject: 0, id: 0, request: 0, second: 0, policy: 0, generation: 0,
    stage: "Invalid", outcome: "None", attempt: 0, offered: false, receipt: "", runNumber: 0
  }

  pure def target(s: Image, subject: int, k: int): Item =
    if (k >= 0 and k < s.items.length())
      (if (s.items[k].subject == subject) s.items[k] else absent)
    else absent

  val stable_result = (output.changed == not(output.stable)) and
    (output.failure == "None" or (output.stable and output.resultId == 0))
  val safe_promotion = output.coveredBefore or not(output.changed) or (
    input.op != "admit_queued" and input.op != "admit_skip" and input.op != "admit_overlap" and
    input.op != "offer_open" and
    (input.op != "claim" or target(image, input.subject, input.key).stage == "Skipped"))
  val legacy_safe = physical(image) and output.debt == debt(image) and stable_result and safe_promotion and
    (not(output.coveredBefore) or covered(image))
  val safe = legacy_safe and covered(image) and image.items.indices().forall(k =>
    (image.items[k].stage != "Queued" or image.entries + 3 <= CAP) and
    (image.items[k].stage != "Claimed" or image.entries + 2 <= CAP) and
    (image.items[k].stage != "Dispatched" or image.entries + 1 <= CAP))

  pure def command(op: str, subject: int, key: int): Input =
    { op: op, subject: subject, key: key, grant: 0 }

  pure val bound: Binding = {
    active: true, policy: 1, bound: 1, generation: 1, revoked: false, watermark: 0,
    changeOp: "", changeKey: 0, changePolicy: 0, changePrior: 0
  }
  pure val normal: Image = { entries: 0, lastId: BASE_ID, bindings: List(bound, bound), items: List() }

  // A definitively refused A, a still-marked A, and a current queued B.
  // They add 4 + 3 + 2 physical rows and owe 0 + 2 + 3.
  pure val legacy: Image = {
    ...normal, entries: 9, lastId: BASE_ID + 12, items: List(
      { ...absent, id: BASE_ID + 1, request: 3, second: 1, policy: 1, generation: 1,
        stage: "Skipped", outcome: "Refused", attempt: BASE_ID + 4, offered: true },
      { ...absent, id: BASE_ID + 6, request: 1, second: 1, policy: 1, generation: 1,
        stage: "Claimed", attempt: BASE_ID + 9, offered: true },
      { ...absent, subject: 1, id: BASE_ID + 10, request: 1, second: 1, policy: 1, generation: 1,
        stage: "Queued" })
  }
  action start(op: str, s: Image): bool = all {
    input' = command(op, 0, 0), image' = s,
    output' = { failure: "None", resultId: 0, changed: false, debt: debt(s),
                stable: true, coveredBefore: covered(s) }
  }
  action init = start("init", normal)
  action init_legacy = start("init_legacy", legacy)

  pure def unchanged(s: Image, failure: str, id: int): Decision =
    { image: s, failure: failure, resultId: id, changed: false }
  pure def reject(s: Image, failure: str): Decision = unchanged(s, failure, 0)
  pure def wrote(s: Image, id: int): Decision =
    { image: s, failure: "None", resultId: id, changed: true }
  pure def putBinding(s: Image, subject: int, b: Binding): Image =
    { ...s, bindings: s.bindings.replaceAt(subject, b) }
  pure def addEntries(s: Image, n: int): Image =
    { ...s, entries: s.entries + n, lastId: s.lastId + n }
  pure def putItem(s: Image, k: int, o: Item): Image =
    { ...s, items: s.items.replaceAt(k, o) }

  pure def current(b: Binding, grant: int): bool =
    b.active and not(b.revoked) and b.policy == b.bound and grant == b.generation
  pure def pinsCurrent(b: Binding, grant: int, o: Item): bool =
    current(b, grant) and o.policy == b.policy and o.generation == b.generation

  pure def admit(s: Image, i: Input, b: Binding, grant: int, admissionOnly: bool): Decision = {
    val skip = i.op != "admit_queued"
    val manual = not(skip) and i.key > 0
    val second = if (manual) 1 else if (skip) i.key else -i.key
    val request = if (manual) i.key else 0
    val prior = s.items.foldl(absent, (found, o) =>
      if (o.subject == i.subject and o.request == request and (manual or o.second == second)) o
      else found)
    val cost = if (skip) 2 else 5
    if (not(current(b, grant))) reject(s, "Denied")
    else if (prior.id != 0) {
      if (manual and (prior.policy != b.policy or prior.generation != grant)) reject(s, "Conflict")
      else unchanged(s, "None", prior.id)
    }
    else if (not(manual) and second <= b.watermark) reject(s, "Conflict")
    else if (s.entries + 2 > CAP or (not(admissionOnly) and s.entries + debt(s) + cost > CAP))
      reject(s, "Exhausted")
    else {
      val after = addEntries(s, 2)
      val withWatermark = if (manual) after else putBinding(after, i.subject, { ...b, watermark: second })
      val o = { ...absent, subject: i.subject, id: s.lastId + 1, request: request,
                second: second, policy: b.policy, generation: grant,
                stage: if (skip) "Skipped" else "Queued",
                outcome: if (i.op == "admit_overlap") "Overlap" else if (skip) "Collapsed" else "None" }
      wrote({ ...withWatermark, lastId: after.lastId + 1, items: s.items.append(o) }, o.id)
    }
  }

  pure def fenceQueued(s: Image, subject: int, grant: int, allQueued: bool): Image = {
    val b = s.bindings[subject]
    range(0, s.items.length()).foldl(s, (after, k) => {
      val o = s.items[k]
      if (o.subject == subject and o.stage == "Queued" and (allQueued or not(pinsCurrent(b, grant, o))))
        putItem(addEntries(after, 1), k, { ...o, stage: "Skipped", outcome: "Stale" })
      else after
    })
  }

  pure def grantUpdate(s: Image, i: Input, b: Binding, grant: int): Decision = {
    val rebind = i.op == "rebind"
    if (rebind and not(b.active)) reject(s, "Denied")
    else if (b.changePrior == grant and b.changePolicy == b.policy and
             b.changeOp == i.op and b.changeKey == i.key) unchanged(s, "None", b.generation)
    else if (grant != b.generation) reject(s, "Conflict")
    else {
      val fenced = fenceQueued(s, i.subject, grant, true)
      if (fenced.entries > CAP) reject(s, "Exhausted")
      else {
        val after = { ...b, generation: b.generation + 1, revoked: not(rebind),
                     bound: if (rebind) b.policy else b.bound,
                     changeOp: i.op, changeKey: i.key, changePolicy: b.policy, changePrior: grant }
        wrote(putBinding(fenced, i.subject, after), after.generation)
      }
    }
  }

  pure def recordItem(s: Image, k: int, o: Item): Decision =
    if (s.entries == CAP) reject(s, "Exhausted")
    else wrote(putItem(addEntries(s, 1), k, o), o.id)

  pure def onItem(s: Image, i: Input, b: Binding, grant: int, o: Item): Decision = {
    val opening = i.op == "offer_open"
    if (o.id == 0) reject(s, "Missing")
    else if (i.op == "claim") {
      if (o.stage != "Queued") reject(s, "Conflict")
      else if (s.entries == CAP) reject(s, "Exhausted")
      else if (not(pinsCurrent(b, grant, o)))
        recordItem(s, i.key, { ...o, stage: "Skipped", outcome: "Stale" })
      else if (s.items.foldl(false, (busy, other) =>
        busy or (other.subject == i.subject and (other.stage == "Claimed" or other.stage == "Dispatched"))))
        reject(s, "Busy")
      else if (not(covered(s))) reject(s, "Exhausted")
      else wrote(putItem(addEntries(s, 1), i.key, { ...o, stage: "Claimed", attempt: s.lastId + 1 }),
                 s.lastId + 1)
    }
    else if (opening or i.op == "offer_close") {
      if (o.stage != "Claimed" or o.offered == opening) reject(s, "Conflict")
      else if (opening and not(covered(s))) reject(s, "Exhausted")
      else wrote(putItem(s, i.key, { ...o, offered: opening }), o.id)
    }
    else if (i.op == "dispatch" or i.op == "dispatch_refused") {
      if (o.stage != "Claimed") reject(s, "Conflict")
      else recordItem(s, i.key, { ...o, stage: "Dispatched", receipt: REPLAY_RECEIPT,
                                 runNumber: if (i.op == "dispatch_refused") 0 else 1 })
    }
    else if (i.op == "finish") {
      if (o.stage != "Dispatched") reject(s, "Conflict")
      else recordItem(s, i.key, { ...o, stage: "Finished",
                                 outcome: if (o.runNumber == 0) "Refused" else "Succeeded" })
    }
    else if (i.op == "fence_queued") {
      if (o.stage != "Queued") reject(s, "Conflict")
      else recordItem(s, i.key, { ...o, stage: "Skipped", outcome: "Stale" })
    }
    else {
      val refusal = i.op == "refuse_offer"
      if (o.stage != "Claimed" or o.offered != refusal) reject(s, "Conflict")
      else recordItem(s, i.key, { ...o, stage: "Skipped", outcome: if (refusal) "Refused" else "Stale" })
    }
  }

  pure def decide(s: Image, i: Input, admissionOnly: bool): Decision = {
    val b = s.bindings[i.subject]
    val grant = if (i.grant == 0) b.generation else i.grant
    if (i.op == "pause" or i.op == "resume") {
      val active = i.op == "resume"
      if (b.active == active) reject(s, "Conflict")
      else wrote(putBinding(s, i.subject, { ...b, active: active, policy: b.policy + 1 }), 0)
    }
    else if (i.op == "fence") {
      val after = fenceQueued(s, i.subject, grant, false)
      if (after.entries > CAP) reject(s, "Exhausted")
      else if (after.entries == s.entries) unchanged(s, "None", 0)
      else wrote(after, 0)
    }
    else if (i.op == "rebind" or i.op == "revoke") grantUpdate(s, i, b, grant)
    else if (i.op == "admit_queued" or i.op == "admit_skip" or i.op == "admit_overlap")
      admit(s, i, b, grant, admissionOnly)
    else onItem(s, i, b, grant, target(s, i.subject, i.key))
  }

  action apply(i: Input, admissionOnly: bool): bool = {
    val after = decide(image, i, admissionOnly)
    all {
      input' = i, image' = after.image,
      output' = { failure: after.failure, resultId: after.resultId, changed: after.changed,
                  debt: debt(after.image), stable: after.image == image, coveredBefore: covered(image) }
    }
  }
  action act(op: str, subject: int, key: int): bool = apply(command(op, subject, key), false)

  // Finite identities, authority versions and physical rows. Both subjects
  // can admit and hold attempts concurrently. Authority transitions run on
  // subject 0 (symmetric with subject 1) to keep exhaustive Veil verification
  // tractable; named runs exercise both subjects directly.
  action step = {
    nondet subject = 0.to(1).oneOf()
    any {
      {
        nondet key = Set(-1, 1).oneOf()
        all { image.items.length() < 3, act("admit_queued", subject, key) }
      },
      {
        nondet op = Set("admit_skip", "admit_overlap").oneOf()
        all { image.items.length() < 3, act(op, subject, 1) }
      },
      {
        nondet key = 0.to(2).oneOf()
        nondet op = Set("claim", "offer_open", "offer_close", "dispatch", "dispatch_refused",
                        "finish", "fence_queued", "fence_unoffered", "refuse_offer").oneOf()
        val o = target(image, subject, key)
        all {
          o.id != 0,
          (op != "dispatch" and op != "dispatch_refused") or (o.stage == "Claimed" and o.offered),
          act(op, subject, key)
        }
      },
      {
        nondet op = Set("pause", "resume", "fence").oneOf()
        all {
          subject == 0,
          op == "fence" or image.bindings[0].policy < 2,
          act(op, 0, 0)
        }
      },
      {
        nondet op = Set("rebind", "revoke").oneOf()
        all {
          subject == 0,
          image.bindings[0].generation < 2,
          apply({ ...command(op, 0, 1), grant: 0 }, false)
        }
      }
    }
  }

  // Same init and regular steps, plus the historical immediate-write guard.
  // Two queues reach 4 entries / 6 owed on regular steps. A third queue then
  // fits the immediate write but costs 5, violating safe at 6 entries / 9 owed.
  action step_admit_only = {
    nondet subject = 0.to(1).oneOf()
    nondet key = 1.to(3).oneOf()
    any { step, apply(command("admit_queued", subject, key), true) }
  }

  run competing_exact_fit_run = init
    .then(act("admit_queued", 0, 1)).expect(output.changed)
    .then(act("admit_queued", 1, -1)).expect(output.changed)
    .then(act("admit_queued", 1, 2)).expect(output.failure == "Exhausted" and output.stable)
    .then(act("admit_skip", 1, 2)).expect(image.entries + output.debt == CAP)
    .then(act("admit_overlap", 0, 1)).expect(output.failure == "Exhausted" and output.stable)
    .then(act("admit_queued", 1, -1)).expect(output.failure == "None" and not(output.changed))
    .then(act("claim", 0, 0))
    .then(act("claim", 1, 1))
    .then(act("offer_open", 0, 0))
    // Closing after confirmed non-publication leaves the attempt reserved.
    .then(act("offer_close", 0, 0))
    .then(act("offer_open", 0, 0))
    .then(act("offer_open", 1, 1))
    .then(act("dispatch", 0, 0))
    .then(act("dispatch_refused", 1, 1))
    .then(act("finish", 1, 1))
    .then(act("finish", 0, 0)).expect(image.entries == CAP and output.debt == 0 and safe)
    .then(act("admit_queued", 0, 1)).expect(output.resultId == BASE_ID + 1 and not(output.changed))

  run bulk_fence_recovery_run = init
    .then(act("admit_queued", 0, 1))
    .then(act("admit_queued", 0, -1))
    .then(act("fence", 0, 0)).expect(output.failure == "None" and not(output.changed))
    .then(act("pause", 0, 0))
    .then(act("fence", 0, 0)).expect(image.entries == 6 and output.debt == 0)
    .then(act("resume", 0, 0))
    .then(act("rebind", 0, 1))
    .then(apply({ ...command("rebind", 0, 1), grant: 1 }, false))
      .expect(output.resultId == 2 and not(output.changed))
    .then(act("admit_queued", 0, 1)).expect(output.failure == "Conflict")
    .then(act("admit_queued", 0, 2)).expect(image.entries + output.debt == 11 and safe)
    .then(act("revoke", 0, 2)).expect(image.items[2].stage == "Skipped" and output.debt == 0)
    .then(act("admit_overlap", 1, 1)).expect(image.entries == 11 and safe)

  run unoffered_and_refuse_run = init
    .then(act("admit_queued", 0, 1))
    .then(act("admit_queued", 0, 2))
    .then(act("claim", 0, 0))
    .then(act("claim", 0, 1)).expect(output.failure == "Busy" and output.stable)
    .then(act("fence_unoffered", 0, 0))
    .then(act("claim", 0, 1))
    .then(act("offer_open", 0, 1))
    .then(act("refuse_offer", 0, 1)).expect(image.entries == 8 and output.debt == 0 and safe)
    .then(act("admit_skip", 1, 1))
    .then(act("admit_overlap", 1, 2)).expect(image.entries == CAP and safe)

  run legacy_deficit_run = init_legacy
    .expect(not(covered(image)) and legacy_safe)
    .then(act("admit_queued", 1, 1)).expect(output.resultId == BASE_ID + 10 and not(output.changed))
    .then(act("admit_queued", 1, 2)).expect(output.failure == "Exhausted" and output.stable)
    .then(act("admit_skip", 1, 1)).expect(output.failure == "Exhausted" and output.stable)
    .then(act("claim", 1, 2)).expect(output.failure == "Exhausted" and output.stable)
    .then(act("offer_close", 0, 1)).expect(output.changed and not(covered(image)))
    .then(act("offer_open", 0, 1)).expect(output.failure == "Exhausted" and output.stable)
    .then(act("pause", 1, 0))
    .then(act("claim", 1, 2)).expect(image.items[2].stage == "Skipped" and covered(image))
    .then(act("offer_open", 0, 1)).expect(output.changed and safe)
    .then(act("refuse_offer", 0, 1)).expect(image.entries == 11 and output.debt == 0 and safe)

  run legacy_reconcile_run = init_legacy
    .then(act("dispatch", 0, 1)).expect(output.changed and not(covered(image)))
    .then(act("finish", 0, 1)).expect(output.changed and not(covered(image)))
    .then(act("fence_queued", 1, 2)).expect(image.entries == CAP and safe)

  run legacy_unoffered_fence_run = init_legacy
    .then(act("offer_close", 0, 1))
    .then(act("fence_unoffered", 0, 1)).expect(output.changed and not(covered(image)))
    .then(act("fence_queued", 1, 2)).expect(image.entries == 11 and safe)

  run legacy_refusal_run = init_legacy
    .then(act("refuse_offer", 0, 1)).expect(output.changed and not(covered(image)))
    .then(act("fence_queued", 1, 2)).expect(image.entries == 11 and safe)
}
