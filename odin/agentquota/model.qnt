module model {
  // Tickets 1..3 represent the final three usable serials. Zero is absent.
  // A replay initializes the reader counter to max(u64)-3 and maps serials back.
  type Ticket = { id: int, account: int, route: str }
  pure val none = { id: 0, account: 0, route: "" }
  type State = {
    serial: int, current: Ticket, phase: str, cause: str,
    left: Ticket, right: Ticket, visible: Ticket,
    launches: int, commits: int, claimed: Set[int], settled: Set[int]
  }
  var s: State
  var op: str
  var arg: int
  var route: str
  var clock: int
  var body: str
  var decision: str

  action record(name: str, n: int, r: str, t: int, payload: str, result: str, after: State): bool = all {
    op' = name, arg' = n, route' = r, clock' = t, body' = payload,
    decision' = result, s' = after
  }

  action init = record("init", 0, "", 0, "", "Ok", {
    serial: 0, current: none, phase: "Empty", cause: "Invalid",
    left: none, right: none, visible: none,
    launches: 0, commits: 0, claimed: Set(), settled: Set()
  })

  // Clock values 0/1/2 mean before/at/after the exclusive grant expiry.
  action begin(a: int, r: str, t: int): bool = {
    val result = if (t >= 1) "Expired_Grant" else if (s.serial == 3) "Exhausted" else "Ok"
    val ticket = { id: s.serial + 1, account: a, route: r }
    record("begin", a, r, t, "", result,
      if (result != "Ok") s else { ...s, current: ticket, serial: ticket.id,
        phase: "Pending", cause: "In_Progress", visible: none })
  }

  action claim(id: int): bool = {
    val result = if (id == 0 or id != s.current.id) "Superseded"
      else if (s.claimed.contains(id)) "Already_Claimed"
      else if (s.cause == "Cancelled") "Cancelled"
      else if (s.left != none and s.right != none) "Busy" else "Ok"
    record("claim", id, "", 0, "", result,
      if (result != "Ok") s else { ...s, phase: "Running",
        claimed: s.claimed.union(Set(id)), launches: s.launches + 1,
        left: if (s.left == none) s.current else s.left,
        right: if (s.left != none) s.current else s.right })
  }

  action cancel(id: int): bool = {
    val ok = id > 0 and id == s.current.id and s.cause == "In_Progress"
    record("cancel", id, "", 0, "", if (ok) "true" else "false",
      if (ok) { ...s, cause: "Cancelled", phase: if (s.phase == "Pending") "Terminal" else s.phase } else s)
  }

  action revoke = record("revoke", 0, "", 0, "", if (s.current == none) "false" else "true",
    if (s.current == none) s else { ...s, current: none, visible: none, phase: "Empty", cause: "Superseded" })

  // "empty" is a valid status document with disabled measurements only.
  action finish(slot: int, t: int, payload: str): bool = {
    val ticket = if (slot == 0) s.left else s.right
    val released = if (slot == 0) { ...s, left: none } else { ...s, right: none }
    val stale = ticket != s.current
    val result = if (stale) "Superseded" else if (s.cause == "Cancelled") "Cancelled"
      else if (t >= 1) "Expired_Grant" else if (payload == "whole") "Ok"
      else if (payload == "empty") "Missing" else "Malformed"
    all {
      ticket != none,
      record("finish", slot, "", t, payload, result,
        if (stale) released else { ...released, phase: "Terminal", cause: result,
          visible: if (result == "Ok") ticket else none, commits: s.commits + 1,
          settled: s.settled.union(Set(ticket.id)) })
    }
  }

  action step = {
    nondet a = oneOf(Set(1, 2))
    nondet r = oneOf(Set("Gemini", "Antigravity"))
    nondet t = oneOf(Set(0, 1, 2))
    nondet b = oneOf(Set("whole", "bad", "empty"))
    any {
      begin(a, r, 0), begin(a, r, t), claim(s.current.id),
      claim(s.serial), cancel(s.current.id), revoke,
      finish(0, t, b), finish(1, t, b)
    }
  }

  def safe = and {
    s.serial >= 0, s.serial <= 3,
    s.current == none or s.current.id == s.serial,
    (s.current == none) == (s.phase == "Empty"),
    s.launches == s.claimed.size(), s.commits == s.settled.size(),
    s.settled.subseteq(s.claimed), s.launches <= s.serial,
    s.left == none or s.left.id != s.right.id,
    Set(s.left, s.right).exclude(Set(none)).forall(x =>
      s.claimed.contains(x.id) and not(s.settled.contains(x.id))),
    (s.phase == "Running") == (s.current != none and Set(s.left, s.right).contains(s.current)),
    (s.visible != none) == (s.cause == "Ok"),
    s.visible == none or (s.visible == s.current and s.phase == "Terminal" and s.settled.contains(s.visible.id))
  }

  run overlap_run = init.then(begin(1, "Gemini", 0)).then(claim(1))
    .then(begin(2, "Antigravity", 0)).then(claim(2))
    .then(begin(1, "Gemini", 0)).then(claim(3)).expect(decision == "Busy")
    .then(finish(0, 0, "whole")).expect(decision == "Superseded" and s.phase == "Pending")
    .then(claim(3)).then(finish(0, 0, "whole")).then(finish(1, 0, "bad"))
    .expect(s.visible.id == 3 and s.commits == 1 and s.launches == 3 and safe)
    .then(begin(2, "Gemini", 0)).expect(decision == "Exhausted" and s.visible.id == 3)
  run expiry_run = init.then(begin(1, "Gemini", 2)).expect(decision == "Expired_Grant")
    .then(begin(1, "Gemini", 0)).then(claim(1)).then(finish(0, 1, "whole"))
    .expect(s.cause == "Expired_Grant" and s.visible == none and safe)
  run cancel_run = init.then(begin(2, "Antigravity", 0)).then(claim(1)).then(claim(1))
    .expect(decision == "Already_Claimed").then(cancel(1)).then(finish(0, 2, "whole"))
    .expect(s.cause == "Cancelled" and s.visible == none and safe)
  run revoke_run = init.then(begin(1, "Gemini", 0)).then(claim(1)).then(revoke)
    .then(finish(0, 0, "whole")).expect(s.phase == "Empty" and s.commits == 0 and safe)
  run invalid_run = init.then(begin(1, "Gemini", 0)).then(claim(1)).then(finish(0, 0, "bad"))
    .expect(s.cause == "Malformed").then(begin(2, "Antigravity", 0)).then(claim(2))
    .then(finish(0, 0, "empty")).expect(s.cause == "Missing" and s.visible == none and safe)
}
