// Independent finite model of one local package session. It never reads the
// implementation. odin/pkgview/replay drives the production decisions with each
// action input and compares every observable.
//
// Facts 0..7 are store root, lock generation, name, version, pin, fingerprint,
// workflows and receipt presence. 1 is the admitted value. Rows are numbered
// 1 and 2 in the project scope and 3 and 4 in the user scope. Tag mask bit 1 is
// tag "a" and bit 2 is tag "b". Row 1 has a and b, row 2 has b, row 3 has a
// and row 4 has no tag.
module model {
  type State = {
    facts: List[int], snap: List[int], captured: bool, cancelled: bool,
    candidate: int, accepted: int, writes: int,
    dependency: bool, defs: int, issues: int, rows: List[int]
  }
  type Input = { op: str, arg: int, num: int }

  pure val good: List[int] = List(1, 1, 1, 1, 1, 1, 1, 1)
  pure val blank: State = {
    facts: good, snap: good, captured: false, cancelled: false,
    candidate: 1, accepted: 0, writes: 0,
    dependency: true, defs: 1, issues: 0, rows: List()
  }

  var cur: State
  var inp: Input
  var status: str

  pure def mk(op: str, arg: int, num: int): Input = { op: op, arg: arg, num: num }
  pure def keep(s: State, st: str): { s: State, st: str } = { s: { ...s, rows: List() }, st: st }

  // The first disagreeing fact names the refusal.
  pure def join(f: List[int]): str =
    if (f[0] != 1) "Roots_Changed"
    else if (f[1] != 1 or f[7] != 1) "Evidence_Changed"
    else if (f[2] != 1) "Identity"
    else if (f[3] != 1) "Version"
    else if (f[4] != 1) "Pin"
    else if (f[5] != 1) "Fingerprint"
    else if (f[6] != 1) "Workflows"
    else "None"

  pure def classify(s: State): str =
    if (join(s.facts) != "None") "ValidLocal"
    else if (s.defs == 0) "Installed"
    else if (not(s.dependency)) "Blocked"
    else if (s.issues > 0) "Blocked"
    else "Ready"

  pure def matches(row: int, mask: int): bool =
    if (mask == 0) true
    else if (mask == 1) row == 1 or row == 3
    else if (mask == 2) row == 1 or row == 2
    else row != 4

  // Every scope is selected first. One global truncation follows.
  pure def cut(found: List[int], limit: int): List[int] =
    if (limit >= length(found)) found else found.slice(0, limit)
  pure def listing(mask: int, limit: int): List[int] =
    cut(List(1, 2, 3, 4).select(r => matches(r, mask)), limit)

  // Init admits an absent destination or an empty directory only. num is the
  // entry count, or -1 for an absent destination.
  pure def initStatus(arg: int, num: int): str =
    if (arg == 1) "Working_Directory"
    else if (num < 0) "None"
    else if (arg == 2) "Not_Directory"
    else if (arg == 3) "Manifest_Exists"
    else if (arg == 4) "Replace"
    else if (num != 0) "Occupied"
    else "None"

  pure def refusal(s: State): str =
    if (s.cancelled) "Cancelled"
    else if (s.snap != s.facts) "Evidence_Changed"
    else join(s.facts)

  pure def settle(s: State, reason: str): { s: State, st: str } =
    keep({ ...s, captured: false, cancelled: false,
           accepted: if (reason == "None") s.candidate else s.accepted }, reason)

  pure def advance(s: State, a: Input): { s: State, st: str } =
    if (a.op == "init")
      (if (initStatus(a.arg, a.num) == "None") keep({ ...s, writes: s.writes + 1 }, "None")
       else keep(s, initStatus(a.arg, a.num)))
    else if (a.op == "capture") keep({ ...s, captured: true, snap: s.facts }, "None")
    else if (a.op == "mutate") keep({ ...s, facts: s.facts.replaceAt(a.arg, a.num) }, "None")
    else if (a.op == "publish") keep({ ...s, candidate: s.candidate + 1 }, "None")
    else if (a.op == "cancel") keep({ ...s, cancelled: true }, "None")
    else if (a.op == "commit")
      (if (not(s.captured)) keep(s, "Unavailable")
       else settle(s, refusal(s)))
    else if (a.op == "dependency") keep({ ...s, dependency: a.arg == 1 }, "None")
    else if (a.op == "defs") keep({ ...s, defs: a.arg }, "None")
    else if (a.op == "issues") keep({ ...s, issues: a.arg }, "None")
    else if (a.op == "classify") keep(s, classify(s))
    else if (a.op == "refresh") keep(s, "Refused")
    else if (a.op == "list") { s: { ...s, rows: listing(a.arg, a.num) }, st: "None" }
    else keep(s, "Unknown")

  action act(a: Input): bool = {
    val r = advance(cur, a)
    all {
      cur' = r.s,
      inp' = a,
      status' = r.st,
    }
  }

  action init = all {
    cur' = blank,
    inp' = mk("init_state", 0, 0),
    status' = "None",
  }

  action step = {
    nondet op = oneOf(Set("init", "capture", "mutate", "publish", "cancel", "commit",
                          "dependency", "defs", "issues", "classify", "refresh", "list"))
    nondet arg = oneOf(0.to(7))
    nondet num = oneOf((-1).to(5))
    val bounded =
      if (op == "init") mk(op, arg % 5, num)
      else if (op == "mutate") mk(op, arg, if (num > 1) 2 else 1)
      else if (op == "list") mk(op, arg % 4, if (num < 0) 0 else num)
      else if (op == "dependency" or op == "defs" or op == "issues") mk(op, arg % 2, 0)
      else mk(op, 0, 0)
    act(bounded)
  }

  val inv = and {
    cur.accepted <= cur.candidate,
    status == "Ready" implies join(cur.facts) == "None",
    status == "Ready" implies cur.dependency and cur.defs > 0 and cur.issues == 0,
    inp.op == "list" implies cur.rows.length() <= inp.num,
  }

  run successTest = init
    .then(act(mk("capture", 0, 0))).then(act(mk("commit", 0, 0)))
    .expect(status == "None" and cur.accepted == 1 and cur.writes == 0)
    .then(act(mk("classify", 0, 0))).expect(status == "Ready")
  run initTest = init
    .then(act(mk("init", 0, -1))).expect(status == "None" and cur.writes == 1)
    .then(act(mk("init", 0, 0))).expect(status == "None" and cur.writes == 2)
    .then(act(mk("init", 4, 2))).expect(status == "Replace" and cur.writes == 2)
    .then(act(mk("init", 3, 1))).expect(status == "Manifest_Exists")
    .then(act(mk("init", 1, 0))).expect(status == "Working_Directory")
    .then(act(mk("init", 2, 0))).expect(status == "Not_Directory")
    .then(act(mk("init", 0, 3))).expect(status == "Occupied")
  run rootTest = init
    .then(act(mk("mutate", 0, 2))).then(act(mk("capture", 0, 0))).then(act(mk("commit", 0, 0)))
    .expect(status == "Roots_Changed" and cur.accepted == 0)
  run digestTest = init
    .then(act(mk("mutate", 4, 2))).then(act(mk("capture", 0, 0))).then(act(mk("commit", 0, 0)))
    .expect(status == "Pin" and cur.accepted == 0)
  run receiptTest = init
    .then(act(mk("mutate", 7, 2))).then(act(mk("capture", 0, 0))).then(act(mk("commit", 0, 0)))
    .expect(status == "Evidence_Changed" and cur.accepted == 0)
  run identityTest = init
    .then(act(mk("mutate", 2, 2))).then(act(mk("capture", 0, 0))).then(act(mk("commit", 0, 0))).expect(status == "Identity")
    .then(act(mk("mutate", 2, 1))).then(act(mk("mutate", 3, 2))).then(act(mk("capture", 0, 0))).then(act(mk("commit", 0, 0))).expect(status == "Version")
    .then(act(mk("mutate", 3, 1))).then(act(mk("mutate", 5, 2))).then(act(mk("capture", 0, 0))).then(act(mk("commit", 0, 0))).expect(status == "Fingerprint")
    .then(act(mk("mutate", 5, 1))).then(act(mk("mutate", 6, 2))).then(act(mk("capture", 0, 0))).then(act(mk("commit", 0, 0))).expect(status == "Workflows")
  run staleTest = init
    .then(act(mk("capture", 0, 0))).then(act(mk("commit", 0, 0)))
    .then(act(mk("publish", 0, 0))).then(act(mk("capture", 0, 0))).then(act(mk("mutate", 4, 2)))
    .then(act(mk("commit", 0, 0))).expect(status == "Evidence_Changed" and cur.accepted == 1)
    .then(act(mk("mutate", 4, 1))).then(act(mk("capture", 0, 0))).then(act(mk("commit", 0, 0)))
    .expect(status == "None" and cur.accepted == 2)
  run cancelTest = init
    .then(act(mk("capture", 0, 0))).then(act(mk("commit", 0, 0)))
    .then(act(mk("publish", 0, 0))).then(act(mk("capture", 0, 0))).then(act(mk("cancel", 0, 0)))
    .then(act(mk("commit", 0, 0))).expect(status == "Cancelled" and cur.accepted == 1)
    .then(act(mk("commit", 0, 0))).expect(status == "Unavailable")
  run dependencyTest = init
    .then(act(mk("dependency", 0, 0))).then(act(mk("classify", 0, 0))).expect(status == "Blocked")
  run gateTest = init
    .then(act(mk("issues", 1, 0))).then(act(mk("classify", 0, 0))).expect(status == "Blocked")
    .then(act(mk("issues", 0, 0))).then(act(mk("defs", 0, 0))).then(act(mk("classify", 0, 0))).expect(status == "Installed")
  run filterTest = init
    .then(act(mk("list", 3, 9))).expect(cur.rows == List(1, 2, 3))
    .then(act(mk("list", 1, 9))).expect(cur.rows == List(1, 3))
    .then(act(mk("list", 0, 3))).expect(cur.rows == List(1, 2, 3))
    .then(act(mk("list", 0, 0))).expect(cur.rows == List())
  run refreshTest = init
    .then(act(mk("refresh", 0, 0))).expect(status == "Refused" and cur.writes == 0)
}
