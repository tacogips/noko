module receipts {
  type Input = { op: str, owner: int, label: int, inode: int, profile: str,
                 writable: bool, revision: int, serial: int, step: int,
                 result: str, cut: str }
  type Row = { ordinal: int, step: int, outcome: str }
  type Slot = { label: int, revision: int, owner: int, rows: List[Row], end: str, sealed: bool }
  type State = { slots: List[Slot], status: str, shown: str, rows: List[Row],
                 issues: int, evaluations: int }
  var inp: Input
  var s: State
  var prior: State

  pure val noInput: Input = { op: "init", owner: 0, label: 0, inode: 1,
    profile: "team", writable: true, revision: 0, serial: 1, step: 0,
    result: "continue", cut: "none" }
  pure val empty: Slot = { label: -1, revision: 0, owner: -1, rows: [], end: "open", sealed: false }
  pure val initial: State = { slots: [empty, empty], status: "ok", shown: "",
    rows: [], issues: 0, evaluations: 0 }

  pure def finish(slot: Slot, end: str, confirm: bool): Slot =
    slot.with("end", end).with("sealed", confirm).with("owner", -1)

  pure def lookup(st: State, label: int): int =
    if (st.slots[0].label == label) 0 else if (st.slots[1].label == label) 1 else -1

  pure def withSlot(st: State, idx: int, value: Slot): State =
    st.with("slots", st.slots.replaceAt(idx, value))

  pure def busy(slot: Slot): bool =
    if (slot.rows.length() == 0) false else slot.rows[slot.rows.length() - 1].outcome == "pending"

  pure def visible(slot: Slot, owner: int): str =
    if (slot.sealed) slot.end
    else if (slot.owner == owner) (if (slot.rows.length() == 0) "accepted" else "running")
    else "uncertain"

  pure def projection(slot: Slot): List[Row] =
    val count = slot.rows.length()
    if (not(slot.sealed) and (slot.end == "succeeded" or slot.end == "failed"))
      slot.rows.replaceAt(count - 1, slot.rows[count - 1].with("outcome", "pending"))
    else slot.rows

  pure def release(slot: Slot, owner: int): Slot =
    if (slot.owner == owner) slot.with("owner", -1) else slot

  pure def operate(st: State, input: Input): State = {
    val clean = st.with("status", "ok").with("shown", "").with("rows", [])
    val idx = lookup(st, input.label)
    val slot = if (idx >= 0) st.slots[idx] else empty
    val free = lookup(st, -1)
    val local = idx >= 0 and slot.owner == input.owner and slot.end == "open"
    val count = slot.rows.length()
    if (input.op == "restart")
      clean.with("slots", [release(st.slots[0], input.owner), release(st.slots[1], input.owner)])
    else if (input.op == "start" or input.op == "read")
      if (input.profile != "team") clean.with("status", "conflict")
      else if (input.op == "read")
        if (idx < 0) clean.with("status", "not_found")
        else if (input.inode != 1) clean.with("status", "corrupt_storage")
        else clean.with("shown", visible(slot, input.owner)).with("rows", projection(slot))
      else if (not(input.writable)) clean.with("status", "write_denied")
      else if (input.inode != 1 or free < 0 and idx < 0) clean.with("status", "unavailable")
      else if (idx >= 0 or input.revision != 0) clean.with("status", "conflict")
      else if (input.cut == "staging") clean.with("status", "unavailable")
      else {
        val intent = empty.with("label", input.label).with("revision", input.revision)
        if (input.cut == "rename")
          withSlot(clean, free, intent).with("status", "publication_uncertain")
        else
          withSlot(clean, free, intent.with("owner", input.owner))
            .with("status", if (input.cut == "reply") "lost" else "accepted")
      }
    else if (not(local)) clean.with("status", "conflict")
    else if (input.op == "issue")
      if (count >= 2) clean.with("status", "unavailable")
      else if (busy(slot) or input.serial != count + 1 or slot.rows.indices().exists(i => slot.rows[i].step == input.step))
        clean.with("status", "conflict")
      else {
        val row = { ordinal: input.serial, step: input.step, outcome: "pending" }
        val issued = slot.with("rows", slot.rows.append(row))
        val lost = input.cut == "issue"
        withSlot(clean, idx, if (lost) issued.with("owner", -1) else issued)
          .with("issues", st.issues + 1).with("evaluations", st.evaluations + (if (lost) 0 else 1))
      }
    else if (input.op == "settle")
      if (not(busy(slot)) or input.serial != count) clean.with("status", "conflict")
      else {
        val outcome = if (input.result == "fail") "failed" else "succeeded"
        val settled = slot.with("rows", slot.rows.replaceAt(count - 1, slot.rows[count - 1].with("outcome", outcome)))
        val after = if (input.result == "continue") settled
          else finish(settled, outcome, input.cut != "terminal")
        withSlot(clean, idx, after)
      }
    else if (input.op == "cancel")
      if (busy(slot)) clean.with("status", "conflict")
      else withSlot(clean, idx, finish(slot, "cancelled", input.cut != "terminal"))
    else clean.with("status", "conflict")
  }

  action init = all { inp' = noInput, s' = initial, prior' = initial }
  action record(input: Input): bool = all {
    inp' = input, prior' = s, s' = operate(s, input)
  }

  action start(owner: int, label: int, cut: str): bool =
    record(noInput.with("op", "start").with("owner", owner).with("label", label).with("cut", cut))
  action read(owner: int, label: int, inode: int): bool =
    record(noInput.with("op", "read").with("owner", owner).with("label", label).with("inode", inode))
  action issue(owner: int, label: int, serial: int, step: int, cut: str): bool =
    record(noInput.with("op", "issue").with("owner", owner).with("label", label)
           .with("serial", serial).with("step", step).with("cut", cut))
  action settle(owner: int, label: int, serial: int, result: str, cut: str): bool =
    record(noInput.with("op", "settle").with("owner", owner).with("label", label)
           .with("serial", serial).with("result", result).with("cut", cut))
  action cancel(owner: int, label: int, cut: str): bool =
    record(noInput.with("op", "cancel").with("owner", owner).with("label", label).with("cut", cut))
  action restart(owner: int): bool = record(noInput.with("op", "restart").with("owner", owner))

  action step = {
    nondet owner = Set(0, 1).oneOf()
    nondet label = Set(0, 1, 2).oneOf()
    nondet serial = Set(1, 2, 3).oneOf()
    nondet branch = Set(0, 1, 2).oneOf()
    nondet inode = Set(1, 2).oneOf()
    nondet profile = Set("team", "other").oneOf()
    nondet writable = Set(true, false).oneOf()
    nondet revision = Set(0, 1).oneOf()
    nondet startCut = Set("none", "staging", "rename", "reply").oneOf()
    nondet issueCut = Set("none", "issue").oneOf()
    nondet stopCut = Set("none", "terminal").oneOf()
    nondet result = Set("continue", "success", "fail").oneOf()
    any {
      record(noInput.with("op", "start").with("owner", owner).with("label", label)
             .with("inode", inode).with("profile", profile).with("writable", writable)
             .with("revision", revision).with("cut", startCut)),
      record(noInput.with("op", "read").with("owner", owner).with("label", label)
             .with("inode", inode).with("profile", profile)),
      issue(owner, label, serial, branch, issueCut),
      settle(owner, label, serial, result, stopCut),
      cancel(owner, label, stopCut),
      restart(owner),
    }
  }

  val safe = and {
    s.slots.length() == 2,
    s.slots[0].label == -1 or s.slots[0].label != s.slots[1].label,
    s.issues == s.slots[0].rows.length() + s.slots[1].rows.length(),
    s.evaluations <= s.issues,
    Set(0, 1).forall(i => {
      val r = s.slots[i]
      val old = prior.slots[i]
      and {
        r.rows.length() <= 2,
        r.rows.indices().forall(j => r.rows[j].ordinal == j + 1 and
          (j == r.rows.length() - 1 or r.rows[j].outcome == "succeeded")),
        not(old.sealed) or r == old,
        old.label == -1 or r.label == old.label and r.revision == old.revision,
        old.owner != -1 or old.label == -1 or r.owner == -1,
        not(r.sealed) or r.owner == -1 and r.end != "open",
      }
    }),
    inp.op == "issue" or s.issues == prior.issues and s.evaluations == prior.evaluations,
    inp.op != "read" or s.slots == prior.slots,
  }

  run crossedOwner_run = init.then(start(0, 0, "none")).then(issue(1, 0, 1, 0, "none"))
    .then(read(1, 0, 1)).expect(s.status == "ok" and s.shown == "uncertain")
  run crossedProject_run = init.then(start(0, 0, "none"))
    .then(read(0, 0, 2)).expect(s.status == "corrupt_storage")
  run duplicate_run = init.then(start(0, 0, "none")).then(start(1, 0, "none"))
    .expect(s.status == "conflict" and s.issues == 0)
  run capacity_run = init.then(start(0, 0, "none")).then(start(1, 1, "none"))
    .then(start(0, 2, "none")).expect(s.status == "unavailable" and s.issues == 0)
  run branch_run = init.then(start(0, 0, "none")).then(issue(0, 0, 1, 0, "none"))
    .then(settle(0, 0, 1, "continue", "none")).then(issue(0, 0, 2, 2, "none"))
    .then(settle(0, 0, 2, "success", "none")).then(read(1, 0, 1))
    .expect(s.shown == "succeeded" and s.rows[1].step == 2)
  run staleSettle_run = init.then(start(0, 0, "none")).then(issue(0, 0, 1, 0, "none"))
    .then(settle(0, 0, 2, "fail", "none")).expect(s.status == "conflict" and busy(s.slots[0]))
  run cancellation_run = init.then(start(0, 0, "none")).then(cancel(0, 0, "none"))
    .then(read(1, 0, 1)).expect(s.shown == "cancelled")
  run issueCut_run = init.then(start(0, 0, "none")).then(issue(0, 0, 1, 0, "issue"))
    .then(restart(0)).then(read(0, 0, 1)).expect(s.shown == "uncertain" and s.evaluations == 0)
  run terminalCut_run = init.then(start(0, 0, "none")).then(issue(0, 0, 1, 0, "none"))
    .then(settle(0, 0, 1, "fail", "terminal")).then(restart(0)).then(read(1, 0, 1))
    .expect(s.shown == "uncertain" and s.rows[0].outcome == "pending")
  run replyLoss_run = init.then(start(0, 0, "reply")).then(issue(0, 0, 1, 0, "none"))
    .then(settle(0, 0, 1, "success", "none")).then(start(0, 0, "none")).then(read(1, 0, 1))
    .expect(s.shown == "succeeded" and s.evaluations == 1)
}
