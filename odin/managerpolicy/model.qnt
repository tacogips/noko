// Quint model of local manager message publication
// (docs/migration/noko-manager-messages.md). One run, two manager names, three
// idempotency keys, two body variants. The order and identity of a publication
// is its position plus one. Every action records its inputs in the post-state.
// `stop` models an interruption between the publication commit and delivery.
// `link` is false for a foreign node key or attachment.
//
// odin/managerpolicy/replay applies each recorded step to the production
// decide, due, settle and outcome procedures and compares every variable.
module manager {
  type Pub = {
    kind: str,
    key: int,
    intent: int,
    rev: int,
    src: int,
    status: str,
    spent: bool,
  }

  var op: str
  var inManager: int
  var inKey: int
  var inIntent: int
  var inRev: int
  var inSource: int
  var inLink: bool
  var inRefuse: bool
  var inStop: bool
  var code: str
  var replayed: bool
  var order: int
  var claim: int
  var runHead: int
  var terminal: bool
  var pubs: List[Pub]
  var kept: bool

  action commitStep(o: str, m: int, k: int, i: int, r: int, s: int, l: bool, f: bool, x: bool,
                    c: str, again: bool, n: int, cl: int, h: int, t: bool, after: List[Pub]): bool = all {
    op' = o,
    inManager' = m,
    inKey' = k,
    inIntent' = i,
    inRev' = r,
    inSource' = s,
    inLink' = l,
    inRefuse' = f,
    inStop' = x,
    code' = c,
    replayed' = again,
    order' = n,
    claim' = cl,
    runHead' = h,
    terminal' = t,
    pubs' = after,
    kept' = (kept and length(after) >= length(pubs) and range(0, length(pubs)).foldl(true, (ok, j) =>
      ok and after[j].kind == pubs[j].kind and after[j].key == pubs[j].key and after[j].intent == pubs[j].intent
      and after[j].rev == pubs[j].rev and after[j].src == pubs[j].src
      and (pubs[j].status == "pending" or after[j].status == pubs[j].status))),
  }

  action init: bool = all {
    op' = "init",
    inManager' = 0,
    inKey' = 0,
    inIntent' = 0,
    inRev' = 0,
    inSource' = 0,
    inLink' = false,
    inRefuse' = false,
    inStop' = false,
    code' = "",
    replayed' = false,
    order' = 0,
    claim' = 0,
    runHead' = 1,
    terminal' = false,
    pubs' = [],
    kept' = true,
  }

  action publish(o: str, m: int, k: int, i: int, r: int, s: int, l: bool, f: bool, x: bool): bool =
    val other = claim != 0 and claim != m
    val missing = claim == 0 and o != "send"
    val found = range(0, length(pubs)).foldl(-1, (acc, j) =>
      if (claim == m and pubs[j].kind == o and pubs[j].key == k) j else acc)
    val same = found >= 0 and pubs[found].intent == i and pubs[found].rev == r and pubs[found].src == s
    val known = s >= 1 and s <= length(pubs)
    val delivered = known and pubs[s - 1].status == "delivered"
    val openFailure = known and pubs[s - 1].status == "failed" and not(pubs[s - 1].spent)
    val refusal =
      if (other or missing) "MANAGER_SESSION_MISMATCH"
      else if (terminal and o != "send") "SESSION_TERMINAL"
      else if (found >= 0 and not(same)) "IDEMPOTENCY_CONFLICT"
      else if (same) ""
      else if (terminal) "SESSION_TERMINAL"
      else if (r != runHead) "IDEMPOTENCY_CONFLICT"
      else if (not(l)) "INVALID_INPUT"
      else if (o == "replay" and not(known)) "SESSION_NOT_FOUND"
      else if (o == "replay" and not(delivered)) "IDEMPOTENCY_CONFLICT"
      else if (o == "retry" and not(openFailure)) "SESSION_NOT_FOUND"
      else ""
    if (refusal != "")
      commitStep(o, m, k, i, r, s, l, f, x, refusal, false, 0, claim, runHead, terminal, pubs)
    else
      val fresh = not(same)
      val slot = if (fresh) length(pubs) else found
      val added = if (fresh)
          pubs.append({ kind: o, key: k, intent: i, rev: r, src: s, status: "pending", spent: false })
        else pubs
      val spent = if (fresh and o == "retry") added.replaceAt(s - 1, added[s - 1].with("spent", true)) else added
      val dispatch = not(x) and spent[slot].status == "pending" and not(terminal) and spent[slot].rev == runHead
      val after = if (dispatch) spent.replaceAt(slot, spent[slot].with("status", if (f) "failed" else "delivered")) else spent
      val result = if (after[slot].status == "failed") "CONTINUATION_FAILED" else ""
      commitStep(o, m, k, i, r, s, l, f, x, result, not(fresh), slot + 1, if (claim == 0) m else claim, runHead, terminal, after)

  action advanceHead: bool =
    commitStep("advance", 0, 0, 0, 0, 0, false, false, false, "", false, 0, claim, runHead + 1, terminal, pubs)

  action finishRun: bool =
    commitStep("finish", 0, 0, 0, 0, 0, false, false, false, "", false, 0, claim, runHead, true, pubs)

  action stepSend: bool = {
    nondet m = Set(1, 2).oneOf()
    nondet k = Set(1, 2, 3).oneOf()
    nondet i = Set(1, 2).oneOf()
    nondet r = Set(runHead, 1).oneOf()
    nondet l = Set(true, true, false).oneOf()
    nondet f = Set(true, false).oneOf()
    nondet x = Set(true, false).oneOf()
    publish("send", m, k, i, r, 0, l, f, x)
  }

  action stepRequeue: bool = {
    nondet o = Set("replay", "retry").oneOf()
    nondet m = Set(1, 2).oneOf()
    nondet k = Set(1, 2, 3).oneOf()
    nondet r = Set(runHead, 1).oneOf()
    nondet s = Set(1, 2, 3, 4).oneOf()
    nondet f = Set(true, false).oneOf()
    nondet x = Set(true, false).oneOf()
    publish(o, m, k, 0, r, s, true, f, x)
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
    (claim == 0) == (length(pubs) == 0),
    indexes.forall(a => indexes.forall(b =>
      a == b or pubs[a].kind != pubs[b].kind or pubs[a].key != pubs[b].key)),
    indexes.forall(a => pubs[a].spent implies pubs[a].status == "failed"),
    indexes.forall(a => pubs[a].kind == "replay" implies pubs[pubs[a].src - 1].status == "delivered"),
    indexes.forall(a => pubs[a].kind == "retry" implies
      (pubs[pubs[a].src - 1].status == "failed" and pubs[pubs[a].src - 1].spent)),
    indexes.forall(a => indexes.forall(b =>
      a == b or pubs[a].kind != "retry" or pubs[b].kind != "retry" or pubs[a].src != pubs[b].src)),
    indexes.forall(a => pubs[a].rev <= runHead),
  }

  run first_race_run = init
    .then(publish("send", 1, 1, 1, 1, 0, true, false, false)).expect(claim == 1 and order == 1)
    .then(publish("send", 2, 1, 1, 1, 0, true, false, false))
    .expect(code == "MANAGER_SESSION_MISMATCH" and length(pubs) == 1 and safe)

  run second_race_run = init
    .then(publish("send", 2, 1, 1, 1, 0, true, false, false)).expect(claim == 2 and order == 1)
    .then(publish("send", 1, 1, 1, 1, 0, true, false, false))
    .expect(code == "MANAGER_SESSION_MISMATCH" and length(pubs) == 1 and safe)

  run duplicate_run = init
    .then(publish("send", 1, 1, 1, 1, 0, true, false, false))
    .then(publish("send", 1, 1, 1, 1, 0, true, false, false)).expect(replayed and order == 1 and length(pubs) == 1)
    .then(publish("send", 1, 1, 2, 1, 0, true, false, false)).expect(code == "IDEMPOTENCY_CONFLICT")
    .then(publish("send", 1, 2, 1, 1, 0, true, false, false)).expect(order == 2 and safe)

  run terminal_run = init
    .then(publish("send", 1, 1, 1, 1, 0, true, false, false))
    .then(publish("replay", 1, 2, 0, 1, 1, true, false, false))
    .then(finishRun)
    .then(publish("send", 1, 1, 1, 1, 0, true, false, false)).expect(replayed and code == "")
    .then(publish("replay", 1, 2, 0, 1, 1, true, false, false)).expect(code == "SESSION_TERMINAL")
    .then(publish("send", 1, 3, 1, 1, 0, true, false, false))
    .expect(code == "SESSION_TERMINAL" and length(pubs) == 2 and safe)

  run failure_chain_run = init
    .then(publish("send", 1, 1, 1, 1, 0, true, false, false))
    .then(publish("replay", 1, 1, 0, 1, 1, true, false, false))
    .then(publish("send", 1, 2, 2, 1, 0, true, true, false)).expect(code == "CONTINUATION_FAILED" and order == 3)
    .then(publish("retry", 1, 1, 0, 1, 3, true, true, false)).expect(code == "CONTINUATION_FAILED" and order == 4)
    .then(publish("retry", 1, 1, 0, 1, 3, true, false, false)).expect(replayed and order == 4)
    .then(publish("retry", 1, 2, 0, 1, 3, true, false, false)).expect(code == "SESSION_NOT_FOUND")
    .then(publish("retry", 1, 2, 0, 1, 4, true, false, false))
    .expect(code == "" and order == 5 and length(pubs) == 5 and safe)

  run stale_run = init
    .then(publish("send", 1, 1, 1, 1, 0, true, false, false))
    .then(advanceHead)
    .then(publish("send", 1, 1, 1, 1, 0, true, false, false)).expect(replayed and order == 1)
    .then(publish("send", 1, 2, 1, 1, 0, true, false, false)).expect(code == "IDEMPOTENCY_CONFLICT")
    .then(publish("replay", 1, 1, 0, 2, 9, true, false, false)).expect(code == "SESSION_NOT_FOUND" and safe)

  run recovery_run = init
    .then(publish("send", 1, 1, 1, 1, 0, true, false, true)).expect(pubs[0].status == "pending")
    .then(publish("replay", 1, 2, 0, 1, 1, true, false, false)).expect(code == "IDEMPOTENCY_CONFLICT")
    .then(publish("send", 1, 1, 1, 1, 0, true, false, false))
    .expect(replayed and pubs[0].status == "delivered" and safe)

  run stale_pending_run = init
    .then(publish("send", 1, 1, 1, 1, 0, true, false, true))
    .then(advanceHead)
    .then(publish("send", 1, 1, 1, 1, 0, true, false, false))
    .expect(replayed and pubs[0].status == "pending" and safe)

  run broken_link_run = init
    .then(publish("send", 1, 1, 1, 1, 0, false, false, false))
    .expect(code == "INVALID_INPUT" and claim == 0 and length(pubs) == 0 and safe)
}
