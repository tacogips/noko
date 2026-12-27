// Quint model of the historical event and reply reads
// (docs/migration/noko-event-and-reply-history.md). One request at a time goes
// idle, admitted, scanning, complete and then published or refused. The list
// operation keeps a bounded tail window over matching records. The replies
// operation keeps the newest keys. Decoding, descriptors and SQLite are native
// obligations and stay out of the model. odin/eventhistory/replay rebuilds each
// state from the inputs through production policy decisions. `safe` is written
// from the design text, not from the transitions.
module model {
  type Entry = {
    id: int, rid: str, source: str, event: str, rule: str, envelopeEvent: str, kind: str, sound: bool
  }
  type Reply = { id: int, created: int, rowid: int, outcome: str, sound: bool }
  type Data = { present: bool, records: List[Entry], replies: List[Reply] }
  type Inp = { act: str, op: str, status: str, limit: int, wanted: str }
  type St = {
    phase: str, op: str, status: str, limit: int, wanted: str, cursor: int,
    window: List[int], out: List[int], replyIds: List[int], replyStates: List[str],
    stable: bool, err: str, vis: List[int]
  }

  var inp: Inp
  var data: Data
  var st: St

  pure val noData: Data = { present: false, records: List(), replies: List() }
  pure val idle: St = {
    phase: "idle", op: "none", status: "any", limit: 0, wanted: "", cursor: 0,
    window: List(), out: List(), replyIds: List(), replyStates: List(),
    stable: true, err: "none", vis: List()
  }

  pure def plain(act: str): Inp = { act: act, op: "none", status: "any", limit: 0, wanted: "" }

  pure def refused(s: St, why: str): St =
    { ...s, phase: "refused", err: why, window: List(), out: List(), replyIds: List(), replyStates: List(), vis: List() }

  pure def statusOk(v: str): bool = Set("any", "dispatched", "skipped", "failed").contains(v)
  pure def matching(status: str, kind: str): bool = status == "any" or status == kind

  pure def lastN(l: List[int], n: int): List[int] =
    if (length(l) > n) l.slice(length(l) - n, length(l)) else l

  pure def firstN(l: List[int], n: int): List[int] = if (length(l) > n) l.slice(0, n) else l

  pure def reversed(l: List[int]): List[int] = l.foldl(List(), (acc, x) => List(x).concat(acc))

  pure def before(a: Reply, b: Reply): bool =
    a.created > b.created or (a.created == b.created and a.rowid > b.rowid)

  pure def stateOf(outcome: str): str =
    if (outcome == "pending") "claimed"
    else if (outcome == "delivered") "delivered"
    else if (outcome == "rejected" or outcome == "no_effect") "rejected"
    else "dispatch_started"

  // Request identifiers are one-based positions in the reply list.
  pure def placed(d: Data, ids: List[int], row: Reply, n: int): List[int] = {
    val ahead = ids.select(i => before(d.replies[i - 1], row))
    val behind = ids.select(i => not(before(d.replies[i - 1], row)))
    firstN(ahead.append(row.id).concat(behind), n)
  }

  pure def statesOf(d: Data, ids: List[int]): List[str] =
    ids.foldl(List(), (acc, i) => acc.append(stateOf(d.replies[i - 1].outcome)))

  pure def admit(op: str, status: str, limit: int, wanted: str): St = {
    val asked = { ...idle, phase: "admitted", op: op, status: status, limit: limit, wanted: wanted }
    if (limit < 1 or limit > 1000) refused(asked, "limit")
    else if (not(statusOk(status))) refused(asked, "status")
    else asked
  }

  pure def started(s: St, d: Data): St =
    if (d.present) { ...s, phase: "scanning" }
    else if (s.op == "list") { ...s, phase: "complete" }
    else if (s.op == "exact") refused(s, "not_found")
    else refused(s, "missing")

  pure def total(s: St, d: Data): int = if (s.op == "replies") length(d.replies) else length(d.records)

  pure def scanEntry(s: St, e: Entry): St =
    if (not(e.sound)) refused(s, "invalid")
    else if (matching(s.status, e.kind))
      { ...s, cursor: s.cursor + 1, window: lastN(s.window.append(e.id), s.limit) }
    else { ...s, cursor: s.cursor + 1 }

  pure def oneKey(a: Entry, b: Entry): bool =
    a.source == b.source and a.event == b.event and a.rule == b.rule

  pure def scanExact(s: St, d: Data, e: Entry): St =
    if (not(e.sound)) refused(s, "invalid")
    else if (e.rid != s.wanted) { ...s, cursor: s.cursor + 1 }
    else if (e.event != e.envelopeEvent) refused(s, "conflict")
    else if (if (length(s.window) > 0) not(oneKey(d.records[s.window[0] - 1], e)) else false) refused(s, "conflict")
    else { ...s, cursor: s.cursor + 1, window: List(e.id) }

  pure def scanReply(s: St, d: Data, r: Reply): St =
    if (not(r.sound)) refused(s, "invalid")
    else {
      val ids = placed(d, s.replyIds, r, s.limit)
      { ...s, cursor: s.cursor + 1, replyIds: ids, replyStates: statesOf(d, ids) }
    }

  pure def published(s: St): St =
    if (not(s.stable)) refused(s, "changed")
    else if (s.op == "exact" and s.window == List()) refused(s, "not_found")
    else { ...s, phase: "published", vis: if (s.op == "replies") s.replyIds else s.out }

  action init: bool = all {
    inp' = plain("init"),
    data' = noData,
    st' = idle,
  }

  action requested(op: str, status: str, limit: int, wanted: str, source: Data): bool = all {
    st.phase == "idle",
    inp' = { act: "request", op: op, status: status, limit: limit, wanted: wanted },
    data' = source,
    st' = admit(op, status, limit, wanted),
  }

  action request(op: str, status: str, limit: int, source: Data): bool =
    requested(op, status, limit, "", source)

  action exact(wanted: str, source: Data): bool =
    requested("exact", "any", 1, wanted, source)

  action move(act: str, after: St): bool = all {
    inp' = plain(act),
    data' = data,
    st' = after,
  }

  action begin: bool = all {
    st.phase == "admitted",
    move("begin", started(st, data)),
  }

  action scanOne: bool = all {
    st.phase == "scanning",
    st.cursor < total(st, data),
    move("scan", if (st.op == "list") scanEntry(st, data.records[st.cursor]) else if (st.op == "exact") scanExact(st, data, data.records[st.cursor]) else scanReply(st, data, data.replies[st.cursor])),
  }

  action finish: bool = all {
    st.phase == "scanning",
    st.cursor == total(st, data),
    move("finish", { ...st, phase: "complete", out: reversed(st.window) }),
  }

  action replaced: bool = all {
    or { st.phase == "scanning", st.phase == "complete" },
    move("replace", { ...st, stable: false }),
  }

  action publish: bool = all {
    st.phase == "complete",
    move("publish", published(st)),
  }

  action reset: bool = all {
    or { st.phase == "published", st.phase == "refused" },
    inp' = plain("reset"),
    data' = noData,
    st' = idle,
  }

  // ---------------------------------------------------------------------
  // Inputs
  // ---------------------------------------------------------------------
  pure def entry(id: int, kind: str): Entry = { id: id, rid: "other", source: "source", event: "event", rule: "rule", envelopeEvent: "event", kind: kind, sound: true }
  pure def reply(id: int, created: int, rowid: int, outcome: str): Reply =
    { id: id, created: created, rowid: rowid, outcome: outcome, sound: true }

  pure val mixed: Data = {
    present: true,
    records: List(entry(1, "skipped"), entry(2, "failed"), entry(3, "failed"), entry(4, "dispatched")),
    replies: List()
  }
  pure val corrupt: Data = {
    ...mixed, records: mixed.records.append({ ...entry(5, "skipped"), sound: false })
  }
  pure val tied: Data = {
    present: true, records: List(),
    replies: List(reply(1, 10, 1, "pending"), reply(2, 10, 2, "delivered"), reply(3, 10, 3, "no_effect"))
  }
  pure val newer: Data = {
    present: true, records: List(),
    replies: List(reply(1, 20, 1, "uncertain"), reply(2, 10, 2, "rejected"), reply(3, 15, 3, "mystery"))
  }

  pure def history(records: List[Entry]): Data = { ...noData, present: true, records: records }
  pure def target(id: int, kind: str): Entry = { ...entry(id, kind), rid: "target" }
  pure val olderHit = history(List(target(1, "dispatched"), entry(2, "dispatched"), entry(3, "failed")))
  pure val laterHit = history(List(entry(1, "dispatched"), target(2, "dispatched")))
  pure val correction = history(olderHit.records.append(target(4, "failed")))
  pure val conflict = history(List(target(1, "dispatched"), { ...target(2, "failed"), source: "different" }))
  pure val inconsistent = history(List({ ...target(1, "dispatched"), envelopeEvent: "different" }))
  pure val lateInvalid = history(List(target(1, "dispatched"), { ...entry(2, "failed"), sound: false }))

  action step: bool = any {
    all {
      nondet op = oneOf(Set("list", "replies"))
      nondet status = oneOf(Set("any", "any", "dispatched", "skipped", "failed", "bogus"))
      nondet limit = oneOf(Set(0, 1, 2, 2, 3, 3, 1001))
      nondet source = oneOf(Set(noData, mixed, corrupt, tied, newer))
      request(op, status, limit, source)
    },
    all {
      nondet wanted = oneOf(Set("target", "missing"))
      nondet source = oneOf(Set(noData, olderHit, laterHit, correction, conflict, inconsistent, lateInvalid))
      exact(wanted, source)
    },
    begin,
    scanOne,
    finish,
    replaced,
    publish,
    reset,
  }

  // ---------------------------------------------------------------------
  // Invariant, from the design text
  // ---------------------------------------------------------------------
  pure def selected(d: Data, status: str, limit: int): List[int] = {
    val ids = d.records.foldl(List(), (acc, e) => if (matching(status, e.kind)) List(e.id).concat(acc) else acc)
    firstN(ids, limit)
  }

  pure def exactPrefix(d: Data, wanted: str, count: int): List[Entry] =
    d.records.slice(0, count).select(e => e.rid == wanted)

  pure def lastToken(matches: List[Entry]): List[int] =
    if (matches == List()) List() else List(matches[length(matches) - 1].id)

  pure def compatible(matches: List[Entry]): bool =
    if (matches == List()) true
    else matches.foldl(true, (ok, e) => ok and e.event == e.envelopeEvent and oneKey(matches[0], e))

  val exactSafe = {
    val prefix = exactPrefix(data, st.wanted, st.cursor)
    val full = exactPrefix(data, st.wanted, length(data.records))
    val validPrefix = data.records.slice(0, st.cursor).foldl(true, (ok, e) => ok and e.sound)
    and {
      (Set("scanning", "complete", "published").contains(st.phase)) implies (
        st.window == lastToken(prefix) and compatible(prefix) and validPrefix),
      (st.phase == "published") implies (
        st.cursor == length(data.records) and length(full) > 0 and st.vis == lastToken(full)),
      (st.err == "not_found") implies (not(data.present) or
        (st.stable and st.cursor == length(data.records) and full == List() and validPrefix)),
      if (st.err == "invalid") not(data.records[st.cursor].sound) else true,
      if (st.err == "conflict") not(compatible(exactPrefix(data, st.wanted, st.cursor + 1))) else true,
    }
  }

  val safe = and {
    if (st.op == "exact") exactSafe else true,
    // Rows are visible only after publication.
    (st.phase != "published") implies (st.vis == List()),
    // Refusal keeps nothing.
    (st.phase == "refused") implies (st.out == List() and st.window == List() and st.replyIds == List()),
    // Publication needs an unchanged source and no error.
    (st.phase == "published") implies (st.stable and st.err == "none"),
    // The list result is take limit (reverse (filter p records)).
    (st.phase == "published" and st.op == "list") implies (st.vis == selected(data, st.status, st.limit)),
    (st.phase == "published" and st.op == "replies") implies (
      length(st.vis) == (if (length(data.replies) < st.limit) length(data.replies) else st.limit)
      and length(st.replyStates) == length(st.vis)
    ),
    length(st.window) <= 1000,
    (st.phase == "scanning") implies (length(st.window) <= st.limit),
  }

  // ---------------------------------------------------------------------
  // Deterministic witnesses
  // ---------------------------------------------------------------------
  run missing_log_run = init
    .then(request("list", "any", 2, noData)).expect(st.phase == "admitted" and safe)
    .then(begin).expect(st.phase == "complete" and safe)
    .then(publish).expect(st.phase == "published" and st.vis == List() and safe)

  run invalid_args_run = init
    .then(request("list", "any", 0, mixed)).expect(st.phase == "refused" and st.err == "limit" and safe)
    .then(reset)
    .then(request("replies", "any", 1001, tied)).expect(st.phase == "refused" and st.err == "limit" and safe)
    .then(reset)
    .then(request("list", "bogus", 1, mixed)).expect(st.phase == "refused" and st.err == "status" and safe)

  // Filter before truncating. The newest record does not match.
  run filtered_window_run = init
    .then(request("list", "failed", 1, mixed))
    .then(begin)
    .then(scanOne).expect(st.window == List() and safe)
    .then(scanOne).expect(st.window == List(2) and safe)
    .then(scanOne).expect(st.window == List(3) and safe)
    .then(scanOne).expect(st.window == List(3) and safe)
    .then(finish).expect(st.out == List(3) and safe)
    .then(publish).expect(st.vis == List(3) and safe)

  // More matches than the limit evict the oldest.
  run eviction_run = init
    .then(request("list", "any", 2, mixed))
    .then(begin)
    .then(scanOne)
    .then(scanOne).expect(st.window == List(1, 2) and safe)
    .then(scanOne).expect(st.window == List(2, 3) and safe)
    .then(scanOne).expect(st.window == List(3, 4) and safe)
    .then(finish).expect(st.out == List(4, 3) and safe)
    .then(publish).expect(st.vis == List(4, 3) and safe)

  run late_corruption_run = init
    .then(request("list", "any", 1, corrupt))
    .then(begin)
    .then(scanOne)
    .then(scanOne)
    .then(scanOne)
    .then(scanOne).expect(st.window == List(4) and safe)
    .then(scanOne).expect(st.phase == "refused" and st.err == "invalid" and st.vis == List() and safe)

  run replacement_run = init
    .then(request("list", "failed", 2, mixed))
    .then(begin)
    .then(scanOne)
    .then(scanOne)
    .then(replaced)
    .then(scanOne)
    .then(scanOne)
    .then(finish).expect(st.out == List(3, 2) and safe)
    .then(publish).expect(st.phase == "refused" and st.err == "changed" and st.vis == List() and safe)

  run missing_schema_run = init
    .then(request("replies", "any", 1, noData))
    .then(begin).expect(st.phase == "refused" and st.err == "missing" and safe)

  run ties_run = init
    .then(request("replies", "any", 2, tied))
    .then(begin)
    .then(scanOne)
    .then(scanOne)
    .then(scanOne).expect(st.replyIds == List(3, 2) and st.replyStates == List("rejected", "delivered") and safe)
    .then(finish)
    .then(publish).expect(st.vis == List(3, 2) and safe)

  run newer_time_run = init
    .then(request("replies", "any", 3, newer))
    .then(begin)
    .then(scanOne)
    .then(scanOne)
    .then(scanOne)
    .then(finish)
    .then(publish).expect(st.vis == List(1, 3, 2) and st.replyStates == List("dispatch_started", "dispatch_started", "rejected") and safe)

  run restored_success_run = init
    .then(request("list", "any", 1, corrupt))
    .then(begin)
    .then(scanOne)
    .then(scanOne)
    .then(scanOne)
    .then(scanOne)
    .then(scanOne).expect(st.phase == "refused" and safe)
    .then(reset).expect(st == idle and safe)
    .then(request("list", "skipped", 1, mixed))
    .then(begin)
    .then(scanOne)
    .then(scanOne)
    .then(scanOne)
    .then(scanOne)
    .then(finish)
    .then(publish).expect(st.phase == "published" and st.vis == List(1) and safe)

  run exact_missing_run = init
    .then(exact("target", noData)).then(begin).expect(st.err == "not_found" and safe)
    .then(reset).then(exact("missing", laterHit)).then(begin)
    .then(scanOne).then(scanOne).then(finish).then(publish)
    .expect(st.err == "not_found" and st.vis == List() and safe)

  run exact_older_run = init
    .then(exact("target", olderHit)).then(begin)
    .then(scanOne).then(scanOne).then(scanOne).then(finish).then(publish)
    .expect(st.vis == List(1) and safe)

  run exact_later_run = init
    .then(exact("target", laterHit)).then(begin)
    .then(scanOne).expect(st.window == List() and safe)
    .then(scanOne).expect(st.window == List(2) and safe)
    .then(finish).then(publish).expect(st.vis == List(2) and safe)

  run exact_correction_run = init
    .then(exact("target", correction)).then(begin)
    .then(scanOne).then(scanOne).then(scanOne).then(scanOne).then(finish).then(publish)
    .expect(st.vis == List(4) and safe)

  run exact_conflict_run = init
    .then(exact("target", conflict)).then(begin).then(scanOne).then(scanOne)
    .expect(st.err == "conflict" and safe)
    .then(reset).then(exact("target", inconsistent)).then(begin).then(scanOne)
    .expect(st.err == "conflict" and safe)

  run exact_late_invalid_run = init
    .then(exact("target", lateInvalid)).then(begin)
    .then(scanOne).expect(st.vis == List() and safe)
    .then(scanOne).expect(st.err == "invalid" and safe)

  run exact_replacement_run = init
    .then(exact("target", laterHit)).then(begin)
    .then(scanOne).then(scanOne).then(finish).then(replaced).then(publish)
    .expect(st.err == "changed" and st.vis == List() and safe)
}
