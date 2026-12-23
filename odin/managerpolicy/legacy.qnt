// Quint model of the historical manager wire
// (docs/migration/noko-graphql-manager-operations.md). One run. A request names
// manager 1, manager 2 or none (0). Key 0 is absent. Variant 0 is a null
// message. The owner is 0 (no claim), -1 (private history) or a manager. A
// publication's identity is its position plus one. `stop` interrupts between
// the publication commit and delivery.
//
// odin/managerpolicy/legacy_replay applies each recorded step to the production
// resolve_claim, canonical, admit, due, settle and wire_outcome procedures.
module legacy {
  type Pub = {
    kind: str,
    key: int,
    named: int,
    variant: int,
    src: int,
    rev: int,
    status: str,
    spent: bool,
  }

  var op: str
  var inManager: int
  var inKey: int
  var inVariant: int
  var inRev: int
  var inSource: int
  var inRefuse: bool
  var inStop: bool
  var code: str
  var replayed: bool
  var order: int
  var owner: int
  var runHead: int
  var terminal: bool
  var pubs: List[Pub]
  var kept: bool

  action commitStep(o: str, m: int, k: int, v: int, r: int, s: int, f: bool, x: bool,
                    c: str, again: bool, n: int, ow: int, h: int, t: bool, after: List[Pub]): bool = all {
    op' = o,
    inManager' = m,
    inKey' = k,
    inVariant' = v,
    inRev' = r,
    inSource' = s,
    inRefuse' = f,
    inStop' = x,
    code' = c,
    replayed' = again,
    order' = n,
    owner' = ow,
    runHead' = h,
    terminal' = t,
    pubs' = after,
    kept' = (kept and length(after) >= length(pubs) and range(0, length(pubs)).foldl(true, (ok, j) =>
      ok and after[j].kind == pubs[j].kind and after[j].key == pubs[j].key and after[j].named == pubs[j].named
      and after[j].variant == pubs[j].variant and after[j].src == pubs[j].src and after[j].rev == pubs[j].rev
      and (pubs[j].status == "pending" or after[j].status == pubs[j].status))),
  }

  action init: bool = all {
    op' = "init",
    inManager' = 0,
    inKey' = 0,
    inVariant' = 0,
    inRev' = 0,
    inSource' = 0,
    inRefuse' = false,
    inStop' = false,
    code' = "",
    replayed' = false,
    order' = 0,
    owner' = 0,
    runHead' = 1,
    terminal' = false,
    pubs' = [],
    kept' = true,
  }

  action publish(o: str, m: int, k: int, v: int, r: int, s: int, f: bool, x: bool): bool =
    val named = m != 0
    val other = named and owner > 0 and owner != m
    val adopting = named and owner == -1
    val absent = owner == 0 or adopting
    val missing = absent and o != "send"
    val found = range(0, length(pubs)).foldl(-1, (acc, j) =>
      if (owner != 0 and k != 0 and pubs[j].kind == o and pubs[j].key == k) j else acc)
    val same = found >= 0 and pubs[found].named == m and pubs[found].variant == v and pubs[found].src == s
    val known = owner != 0 and s >= 1 and s <= length(pubs)
    val delivered = known and pubs[s - 1].status == "delivered"
    val openFailure = known and pubs[s - 1].status == "failed" and not(pubs[s - 1].spent)
    val decided =
      if (other or missing) "MANAGER_SESSION_MISMATCH"
      else if (terminal and o != "send") "SESSION_TERMINAL"
      else if (found >= 0 and not(same)) "IDEMPOTENCY_CONFLICT"
      else if (same) ""
      else if (terminal) "SESSION_TERMINAL"
      else if (r != runHead) "IDEMPOTENCY_CONFLICT"
      else if (o == "replay" and not(known)) "SESSION_NOT_FOUND"
      else if (o == "replay" and not(delivered)) "IDEMPOTENCY_CONFLICT"
      else if (o == "retry" and not(openFailure)) "SESSION_NOT_FOUND"
      else ""
    val refusal =
      if (terminal and (decided == "IDEMPOTENCY_CONFLICT" or (decided == "" and same))) "SESSION_TERMINAL"
      else decided
    if (refusal != "")
      commitStep(o, m, k, v, r, s, f, x, refusal, false, 0, owner, runHead, terminal, pubs)
    else
      val fresh = not(same)
      val slot = if (fresh) length(pubs) else found
      val added = if (fresh)
          pubs.append({ kind: o, key: k, named: m, variant: v, src: s, rev: r, status: "pending", spent: false })
        else pubs
      val spent = if (fresh and o == "retry") added.replaceAt(s - 1, added[s - 1].with("spent", true)) else added
      val dispatch = not(x) and spent[slot].status == "pending" and not(terminal) and spent[slot].rev == runHead
      val after = if (dispatch) spent.replaceAt(slot, spent[slot].with("status", if (f) "failed" else "delivered")) else spent
      val result =
        if (after[slot].status == "failed") "CONTINUATION_FAILED"
        else if (after[slot].status == "pending") "SESSION_CONTROL_UNAVAILABLE"
        else ""
      val holder =
        if (not(fresh)) owner
        else if (owner == 0) (if (named) m else -1)
        else if (adopting) m
        else owner
      commitStep(o, m, k, v, r, s, f, x, result, not(fresh), slot + 1, holder, runHead, terminal, after)

  action advanceHead: bool =
    commitStep("advance", 0, 0, 0, 0, 0, false, false, "", false, 0, owner, runHead + 1, terminal, pubs)

  action finishRun: bool =
    commitStep("finish", 0, 0, 0, 0, 0, false, false, "", false, 0, owner, runHead, true, pubs)

  action stepSend: bool = {
    nondet m = Set(0, 0, 1, 2).oneOf()
    nondet k = Set(0, 1, 2).oneOf()
    nondet v = Set(0, 1, 2).oneOf()
    nondet r = Set(runHead, 1).oneOf()
    nondet f = Set(true, false).oneOf()
    nondet x = Set(true, false).oneOf()
    publish("send", m, k, v, r, 0, f, x)
  }

  action stepRequeue: bool = {
    nondet o = Set("replay", "retry").oneOf()
    nondet m = Set(0, 1, 2).oneOf()
    nondet k = Set(0, 1, 2).oneOf()
    nondet r = Set(runHead, 1).oneOf()
    nondet s = Set(1, 2, 3, 4).oneOf()
    nondet f = Set(true, false).oneOf()
    nondet x = Set(true, false).oneOf()
    publish(o, m, k, 0, r, s, f, x)
  }

  action step: bool = any {
    stepSend,
    stepRequeue,
    all { runHead < 3, advanceHead },
    finishRun,
  }

  val indexes = range(0, length(pubs)).foldl(Set(), (acc, j) => acc.union(Set(j)))

  val safe = and {
    kept,
    (owner == 0) == (length(pubs) == 0),
    indexes.forall(a => indexes.forall(b =>
      a == b or pubs[a].key == 0 or pubs[a].kind != pubs[b].kind or pubs[a].key != pubs[b].key)),
    indexes.forall(a => pubs[a].spent implies pubs[a].status == "failed"),
    indexes.forall(a => indexes.forall(b =>
      a == b or pubs[a].kind != "retry" or pubs[b].kind != "retry" or pubs[a].src != pubs[b].src)),
    indexes.forall(a => pubs[a].rev <= runHead),
    (owner > 0) implies indexes.forall(a => pubs[a].named == 0 or pubs[a].named == owner),
    (owner == -1) implies indexes.forall(a => pubs[a].named == 0),
  }

  run first_race_run = init
    .then(publish("send", 1, 1, 1, 1, 0, false, false)).expect(owner == 1 and order == 1)
    .then(publish("send", 2, 1, 1, 1, 0, false, false))
    .expect(code == "MANAGER_SESSION_MISMATCH" and length(pubs) == 1 and safe)

  run second_race_run = init
    .then(publish("send", 2, 1, 1, 1, 0, false, false)).expect(owner == 2 and order == 1)
    .then(publish("send", 1, 1, 1, 1, 0, false, false))
    .expect(code == "MANAGER_SESSION_MISMATCH" and length(pubs) == 1 and safe)

  run identity_run = init
    .then(publish("send", 0, 1, 0, 1, 0, false, false)).expect(owner == -1 and order == 1)
    .then(publish("send", 0, 0, 1, 1, 0, false, false)).expect(order == 2)
    .then(publish("send", 0, 0, 1, 1, 0, false, false)).expect(order == 3)
    .then(publish("replay", 1, 1, 0, 1, 1, false, false)).expect(code == "MANAGER_SESSION_MISMATCH")
    .then(publish("send", 1, 1, 0, 1, 0, false, false)).expect(code == "IDEMPOTENCY_CONFLICT" and owner == -1)
    .then(publish("send", 1, 2, 1, 1, 0, false, false)).expect(owner == 1 and order == 4)
    .then(publish("send", 0, 1, 0, 1, 0, false, false)).expect(replayed and order == 1)
    .then(publish("send", 0, 0, 2, 1, 0, false, false)).expect(owner == 1 and order == 5)
    .then(publish("send", 2, 0, 1, 1, 0, false, false))
    .expect(code == "MANAGER_SESSION_MISMATCH" and length(pubs) == 5 and safe)

  run duplicate_run = init
    .then(publish("send", 1, 1, 1, 1, 0, false, false))
    .then(publish("send", 1, 1, 1, 1, 0, false, false)).expect(replayed and order == 1 and length(pubs) == 1)
    .then(publish("send", 1, 1, 0, 1, 0, false, false)).expect(code == "IDEMPOTENCY_CONFLICT")
    .then(publish("send", 0, 1, 1, 1, 0, false, false))
    .expect(code == "IDEMPOTENCY_CONFLICT" and length(pubs) == 1 and safe)

  run stale_run = init
    .then(publish("send", 1, 1, 1, 1, 0, false, false))
    .then(advanceHead)
    .then(publish("send", 1, 1, 1, 2, 0, false, false)).expect(replayed and order == 1)
    .then(publish("send", 1, 2, 1, 1, 0, false, false))
    .expect(code == "IDEMPOTENCY_CONFLICT" and length(pubs) == 1 and safe)

  run failure_run = init
    .then(publish("send", 1, 1, 1, 1, 0, false, false))
    .then(publish("replay", 1, 1, 0, 1, 1, false, false))
    .then(publish("send", 1, 2, 2, 1, 0, true, false)).expect(code == "CONTINUATION_FAILED" and order == 3)
    .then(publish("retry", 1, 1, 0, 1, 3, true, false)).expect(code == "CONTINUATION_FAILED" and order == 4)
    .then(publish("retry", 1, 1, 0, 1, 3, false, false)).expect(code == "CONTINUATION_FAILED" and replayed)
    .then(publish("retry", 1, 2, 0, 1, 3, false, false)).expect(code == "SESSION_NOT_FOUND")
    .then(publish("retry", 1, 2, 0, 1, 4, false, false))
    .expect(code == "" and order == 5 and length(pubs) == 5 and safe)

  run recovery_run = init
    .then(publish("send", 1, 1, 1, 1, 0, false, true)).expect(code == "SESSION_CONTROL_UNAVAILABLE")
    .then(publish("send", 1, 1, 1, 1, 0, false, false))
    .expect(code == "" and replayed and pubs[0].status == "delivered" and safe)

  run stale_pending_run = init
    .then(publish("send", 1, 1, 1, 1, 0, false, true))
    .then(advanceHead)
    .then(publish("send", 1, 1, 1, 2, 0, false, false))
    .expect(code == "SESSION_CONTROL_UNAVAILABLE" and pubs[0].status == "pending" and safe)

  run terminal_run = init
    .then(publish("send", 1, 1, 1, 1, 0, false, false))
    .then(finishRun)
    .then(publish("send", 1, 1, 1, 1, 0, false, false)).expect(code == "SESSION_TERMINAL")
    .then(publish("send", 1, 2, 1, 1, 0, false, false))
    .expect(code == "SESSION_TERMINAL" and length(pubs) == 1 and safe)
}
