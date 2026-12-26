// Independent finite model of the persistent search index lifecycle: capture,
// source deltas and deletions, build completion of both modes, interruption,
// publication, reader pins, revocation, query, release, rival writers and
// cleanup. It never reads the implementation. odin/searchindex/replay drives
// the production policy decisions (publish_verdict, next_head, sync_verdict,
// live_after, read_verdict, hit_allowed, retire_verdict) from the recorded
// inputs alone and compares the head, both source cursors, the live keys, the
// pins, the generations, the status and the visible IDs after every step.
//
// Three keys: 0 is a board task (code 1) in source 0, 1 and 2 are notes
// (codes 2 and 3) in source 1. A key is eligible when it is present, the
// principal is active and the grant of its source is 1.
module model {
  type Src = { ver:int, img:int, available:bool }
  type World = { s:List[Src], present:List[bool], content:List[int], perm:List[int], principal:int, epoch:int, active:bool }
  type Head = { exists:bool, gen:int, s:List[Src], principal:int, epoch:int, keys:List[bool], content:List[int] }
  type Shadow = {
    on:bool, gen:int, base:int, mode:int, target:Head,
    lit:List[bool], word:List[bool], litdone:bool, worddone:bool
  }
  type State = {
    w:World, head:Head, sh:Shadow, gens:List[int], nextgen:int,
    pin:int, pinv:Head, pending:bool, prior:Head, visible:List[int]
  }
  type Input = { op:str, a:int, b:int }
  type Out = { s:State, st:str }

  pure val src0: Src = { ver:1, img:1, available:true }
  pure val absent: Src = { ver:0, img:0, available:false }
  pure val none3: List[bool] = List(false, false, false)
  pure val nohead: Head = { exists:false, gen:0, s:List(absent, absent), principal:0, epoch:0, keys:none3, content:List(0, 0, 0) }
  pure val noshadow: Shadow = {
    on:false, gen:0, base:0, mode:0, target:nohead,
    lit:none3, word:none3, litdone:false, worddone:false
  }
  pure val world0: World = {
    s:List(src0, src0), present:List(true, true, true), content:List(1, 1, 1),
    perm:List(1, 1), principal:1, epoch:1, active:true
  }
  pure val blank: State = {
    w:world0, head:nohead, sh:noshadow, gens:List(), nextgen:1,
    pin:0, pinv:nohead, pending:false, prior:nohead, visible:List()
  }

  var cur: State
  var prev: State
  var inp: Input
  var status: str

  pure def mk(op: str, a: int, b: int): Input = { op:op, a:a, b:b }
  pure def keep(s: State, st: str): Out = { s:{ ...s, visible:List() }, st:st }

  pure def srcOf(k: int): int = if (k == 0) 0 else 1
  pure def eligible(w: World, k: int): bool = w.present[k] and w.s[srcOf(k)].available and w.active and w.perm[srcOf(k)] == 1
  pure def keysNow(w: World): List[bool] = List(0, 1, 2).foldl(List(), (acc, k) => acc.append(eligible(w, k)))
  pure def has(l: List[int], x: int): bool = l.indices().exists(i => l[i] == x)

  // A committed change: version, image and the key content move together.
  pure def bump(w: World, k: int, p: bool): World = {
    s:w.s.replaceAt(srcOf(k), { ...w.s[srcOf(k)], ver:w.s[srcOf(k)].ver + 1, img:w.s[srcOf(k)].img + 1 }),
    present:w.present.replaceAt(k, p),
    content:w.content.replaceAt(k, w.content[k] + 1),
    perm:w.perm, principal:w.principal, epoch:w.epoch, active:w.active
  }

  // The decisions, written again here from the design rather than from the code.
  pure def pubVerdict(lit: bool, word: bool, ver: bool, pins: bool, grant: bool, base: bool): str =
    if (not(lit and word and ver)) "Incomplete"
    else if (not(pins)) "Pins"
    else if (not(grant)) "Grant"
    else if (not(base)) "Base"
    else "Publish"

  pure def syncVerdict(base: Head, target: Head): str =
    if (not(base.exists)) "Missing"
    else if (base.principal != target.principal or
      Set(0, 1).exists(i => base.s[i].available != target.s[i].available)) "Refused"
    else if (Set(0, 1).exists(i => target.s[i].available and target.s[i].ver < base.s[i].ver)) "Refused"
    else if (target.epoch < base.epoch) "Refused"
    else if (Set(0, 1).exists(i => target.s[i].available and target.s[i].ver == base.s[i].ver and target.s[i].img != base.s[i].img)) "Refused"
    else "Apply"

  pure def readVerdict(h: Head, now: World, want: List[bool]): str =
    if (not(h.exists)) "Missing"
    else if (Set(0, 1).exists(i => want[i] and not(h.s[i].available))) "Widening"
    else if (not(now.active)) "Revoked"
    else if (h.epoch != now.epoch or h.principal != now.principal) "Stale"
    else if (Set(0, 1).exists(i => want[i] and h.s[i] != now.s[i])) "Stale"
    else "Allow"

  pure def targetOf(s: State, gen: int): Head =
    { exists:true, gen:gen, s:s.w.s, principal:s.w.principal, epoch:s.w.epoch, keys:keysNow(s.w), content:s.w.content }

  pure def doCapture(s: State, mode: int): Out =
    if (s.sh.on) keep(s, "Unavailable")
    else if (not(s.w.active)) keep(s, "Denied")
    else if (mode == 1 and syncVerdict(s.head, targetOf(s, s.nextgen)) != "Apply")
      keep(s, syncVerdict(s.head, targetOf(s, s.nextgen)))
    else keep({ ...s,
      sh:{ on:true, gen:s.nextgen, base:if (s.head.exists) s.head.gen else 0, mode:mode,
           target:targetOf(s, s.nextgen), lit:none3, word:none3, litdone:false, worddone:false },
      nextgen:s.nextgen + 1, gens:s.gens.append(s.nextgen) }, "Ok")

  // A build holds the keys of the complete walk only: a key missing from the
  // walk is a tombstone, whatever the base held.
  pure def guard(s: State): str =
    pubVerdict(
      s.sh.litdone, s.sh.worddone,
      (not(s.sh.litdone) or s.sh.lit == s.sh.target.keys) and (not(s.sh.worddone) or s.sh.word == s.sh.target.keys),
      s.sh.target.s == s.w.s,
      s.sh.target.principal == s.w.principal and s.sh.target.epoch == s.w.epoch and s.w.active,
      (if (s.head.exists) s.head.gen else 0) == s.sh.base)

  pure def doPublish(s: State, fault: int): Out =
    if (not(s.sh.on)) keep(s, "Unavailable")
    else if (guard(s) != "Publish")
      keep({ ...s, sh:noshadow, gens:s.gens.select(g => g != s.sh.gen) }, guard(s))
    else if (fault == 0) keep({ ...s, head:s.sh.target, sh:noshadow }, "Ok")
    else keep({ ...s, head:s.sh.target, sh:noshadow, pending:true, prior:s.head }, "Uncertain")

  // Reopen observes the visible install. Restart accepts only an intact candidate.
  pure def recover(s: State, restart: int, choice: int): Out =
    if (restart == 0) keep({ ...s, pending:false, prior:nohead }, "Ok")
    else if (choice == 2) keep(s, "Refused")
    else keep({ ...s, head:if (choice == 0) s.prior else s.head,
                pin:0, pinv:nohead, pending:false, prior:nohead }, "Ok")

  pure def doQuery(s: State, reader: int, scope: int): Out =
    if (reader == 1 and s.pin == 0) keep(s, "Unavailable")
    else if (readVerdict(if (reader == 0) s.head else s.pinv, s.w,
        if (scope == 0) List(true, true) else if (scope == 1) List(true, false) else List(false, true)) != "Allow")
      keep(s, readVerdict(if (reader == 0) s.head else s.pinv, s.w,
        if (scope == 0) List(true, true) else if (scope == 1) List(true, false) else List(false, true)))
    else {
      s:{ ...s, visible:List(0, 1, 2).select(k =>
            (if (scope == 0) true else if (scope == 1) srcOf(k) == 0 else srcOf(k) == 1)
            and (if (reader == 0) s.head else s.pinv).keys[k]
            and (if (reader == 0) s.head else s.pinv).content[k] == s.w.content[k]
            and eligible(s.w, k)).foldl(List(), (acc, k) => acc.append(k + 1)) },
      st:"Ok"
    }

  pure def advance(s: State, a: Input): Out =
    if (s.pending)
      (if (a.op == "recover") recover(s, a.a, a.b) else keep(s, "Unavailable"))
    else if (a.op == "principal")
      keep({ ...s, w:{ ...s.w, principal:a.a + 1 } }, "Ok")
    else if (a.op == "source")
      keep({ ...s, w:{ ...s.w, s:s.w.s.replaceAt(a.a, { ...s.w.s[a.a], available:a.b == 1 }) } }, "Ok")
    else if (a.op == "add") keep({ ...s, w:bump(s.w, a.a, true) }, "Ok")
    else if (a.op == "edit") keep({ ...s, w:bump(s.w, a.a, s.w.present[a.a]) }, "Ok")
    else if (a.op == "remove") keep({ ...s, w:bump(s.w, a.a, false) }, "Ok")
    else if (a.op == "replace")
      keep({ ...s, w:{ ...s.w, s:s.w.s.replaceAt(a.a, { ...s.w.s[a.a], img:s.w.s[a.a].img + 1 }) } }, "Ok")
    else if (a.op == "rollback")
      (if (s.w.s[a.a].ver == 0) keep(s, "Unavailable")
       else keep({ ...s, w:{ ...s.w, s:s.w.s.replaceAt(a.a, { ...s.w.s[a.a], ver:s.w.s[a.a].ver - 1, img:s.w.s[a.a].img + 1 }) } }, "Ok"))
    else if (a.op == "revoke") keep({ ...s, w:{ ...s.w, active:false, epoch:s.w.epoch + 1 } }, "Ok")
    else if (a.op == "restore") keep({ ...s, w:{ ...s.w, active:true, epoch:s.w.epoch + 1 } }, "Ok")
    else if (a.op == "regrant")
      keep({ ...s, w:{ ...s.w, perm:s.w.perm.replaceAt(a.a, a.b), epoch:s.w.epoch + 1 } }, "Ok")
    else if (a.op == "capture") doCapture(s, a.a)
    else if (a.op == "build_lit")
      (if (not(s.sh.on) or s.sh.litdone) keep(s, "Unavailable")
       else keep({ ...s, sh:{ ...s.sh, lit:s.sh.target.keys, litdone:true } }, "Ok"))
    else if (a.op == "build_word")
      (if (not(s.sh.on) or not(s.sh.litdone) or s.sh.worddone) keep(s, "Unavailable")
       else keep({ ...s, sh:{ ...s.sh, word:s.sh.target.keys, worddone:true } }, "Ok"))
    else if (a.op == "interrupt")
      (if (not(s.sh.on)) keep(s, "Unavailable") else keep({ ...s, sh:noshadow }, "Ok"))
    else if (a.op == "publish") doPublish(s, a.a)
    else if (a.op == "rival")
      keep({ ...s, head:targetOf(s, s.nextgen), nextgen:s.nextgen + 1, gens:s.gens.append(s.nextgen) }, "Ok")
    else if (a.op == "pin")
      (if (not(s.head.exists) or s.pin != 0) keep(s, "Unavailable") else keep({ ...s, pin:s.head.gen, pinv:s.head }, "Ok"))
    else if (a.op == "release")
      (if (s.pin == 0) keep(s, "Unavailable") else keep({ ...s, pin:0, pinv:nohead }, "Ok"))
    else if (a.op == "query") doQuery(s, a.a, a.b)
    else if (a.op == "cleanup")
      (if (s.sh.on) keep(s, "Unavailable")
       else keep({ ...s, gens:s.gens.select(g => not(not(s.head.exists and g == s.head.gen) and g != s.pin)) }, "Ok"))
    else keep(s, "Unavailable")

  action init = all { cur' = blank, prev' = blank, inp' = mk("init", 0, 0), status' = "Ok" }
  action act(a: Input): bool = {
    val d = advance(cur, a)
    all { cur' = d.s, prev' = cur, inp' = a, status' = d.st }
  }

  pure def choose(k: int, a: int, b: int): Input =
    if (k == 0) mk("add", a, 0)
    else if (k == 1) mk("edit", a, 0)
    else if (k == 2) mk("remove", a, 0)
    else if (k == 3) mk("replace", a % 2, 0)
    else if (k == 4) mk("rollback", a % 2, 0)
    else if (k == 5) mk("revoke", 0, 0)
    else if (k == 6) mk("restore", 0, 0)
    else if (k == 7) mk("regrant", a % 2, b % 2)
    else if (k == 8) mk("capture", a % 2, 0)
    else if (k == 9) mk("build_lit", 0, 0)
    else if (k == 10) mk("build_word", 0, 0)
    else if (k == 11) mk("interrupt", 0, 0)
    else if (k == 12) mk("publish", 0, 0)
    else if (k == 13) mk("rival", 0, 0)
    else if (k == 14) mk("pin", 0, 0)
    else if (k == 15) mk("release", 0, 0)
    else if (k == 16) mk("query", a % 2, b)
    else if (k == 17) mk("cleanup", 0, 0)
    else if (k == 18) mk("principal", a % 2, 0)
    else if (k == 19) mk("source", a % 2, b % 2)
    else if (k == 20) mk("recover", a % 2, b)
    else mk("publish", 1, 0)

  // Retain the original distribution for the eight seeded reach witnesses.
  // Seeded safety runs and the induction use all actions through step.
  action reachStep = {
    nondet k = 0.to(17).oneOf()
    nondet a = 0.to(2).oneOf()
    nondet b = 0.to(2).oneOf()
    act(choose(k, a, b))
  }

  action step = {
    nondet k = 0.to(21).oneOf()
    nondet a = 0.to(2).oneOf()
    nondet b = 0.to(2).oneOf()
    act(choose(k, a, b))
  }

  // Independent criteria for a verified rename, including the observed base.
  pure def installAllowed(s: State): bool = and {
    not(s.pending), s.sh.on, s.sh.litdone, s.sh.worddone,
    s.sh.lit == s.sh.target.keys, s.sh.word == s.sh.target.keys,
    s.w.s == s.sh.target.s, s.w.active,
    s.w.principal == s.sh.target.principal, s.w.epoch == s.sh.target.epoch,
    (if (s.head.exists) s.head.gen else 0) == s.sh.base
  }

  // Safety.
  val safe = and {
    // The head names a generation that exists, and a pinned generation survives.
    cur.head.exists implies has(cur.gens, cur.head.gen),
    cur.pin != 0 implies has(cur.gens, cur.pin),
    cur.sh.on implies has(cur.gens, cur.sh.gen),
    // Visibility requires a verified rename, independent of acknowledgement.
    (cur.head != prev.head) implies (inp.op == "rival"
      or (inp.op == "publish" and (status == "Ok" or status == "Uncertain"))
      or (inp.op == "recover" and prev.pending and inp.a == 1 and inp.b == 0 and status == "Ok")),
    (inp.op == "publish") implies and {
      (status == "Ok") == (installAllowed(prev) and inp.a == 0),
      (status == "Uncertain") == (installAllowed(prev) and inp.a == 1),
      if (status == "Ok" or status == "Uncertain") cur.head == prev.sh.target else cur.head == prev.head,
      (status == "Uncertain") implies (cur.pending and cur.prior == prev.head and cur.gens == prev.gens)
    },
    (inp.op == "recover" and status == "Ok") implies and {
      prev.pending, not(cur.pending), cur.gens == prev.gens,
      cur.head == (if (inp.a == 1 and inp.b == 0) prev.prior else prev.head),
      (inp.a == 1) implies (cur.pin == 0)
    },
    (prev.pending and status != "Ok") implies (cur.pending and cur.prior == prev.prior and cur.head == prev.head),
    (prev.pin != 0 and cur.pin != 0) implies (cur.pin == prev.pin and cur.pinv == prev.pinv),
    (inp.op == "interrupt") implies (cur.head == prev.head),
    // Nothing is visible without a successful query, and only eligible keys are.
    (status != "Ok") implies (cur.visible == List()),
    (cur.visible != List()) implies (inp.op == "query"),
    cur.visible.indices().forall(i => eligible(cur.w, cur.visible[i] - 1)),
    // Gate before rank: a revoked or moved read shows nothing.
    (inp.op == "query" and (status == "Revoked" or status == "Stale")) implies (cur.visible == List())
  }

  // Reachable states also number generations below nextgen, and an open build
  // is neither the head nor pinned.
  pure def headOf(b: (bool, bool, bool, bool, bool, bool), n: (int, int, int, int, int, int, int, int, int, int)): Head = {
    exists:b._1, gen:n._1, s:List({ ver:n._2, img:n._3, available:b._5 }, { ver:n._4, img:n._5, available:b._6 }),
    principal:n._10, epoch:n._6,
    keys:List(b._2, b._3, b._4), content:List(n._7, n._8, n._9)
  }
  pure def framedState(s: State): bool = and {
    s.nextgen >= 1, s.pin >= 0,
    s.gens.indices().forall(i => 1 <= s.gens[i] and s.gens[i] < s.nextgen),
    s.head.exists implies has(s.gens, s.head.gen),
    s.pin != 0 implies (has(s.gens, s.pin) and s.pinv.exists and s.pinv.gen == s.pin),
    s.pending implies (s.head.exists and not(s.sh.on) and
      (s.prior.exists implies has(s.gens, s.prior.gen))),
    s.sh.on implies (s.sh.target.exists and s.sh.target.gen == s.sh.gen),
    s.sh.on implies has(s.gens, s.sh.gen),
    s.sh.on implies (s.sh.gen != s.pin and (s.head.exists implies s.head.gen != s.sh.gen))
  }

  val inductive = safe and framedState(cur)

  // Project the predecessor for one step. Nine generation IDs cover every
  // predecessor needed through depth eight because each step allocates at most one.
  action anywhere = {
    nondet sv = tuples(Int, Int, Int, Int).oneOf()
    nondet here = tuples(Bool, Bool, Bool, Bool, Bool, Bool).oneOf()
    nondet wn = tuples(Int, Int, Int, Int, Int, Int, Int).oneOf()
    nondet hb = tuples(Bool, Bool, Bool, Bool, Bool, Bool).oneOf()
    nondet hn = tuples(Int, Int, Int, Int, Int, Int, Int, Int, Int, Int).oneOf()
    nondet pb = tuples(Bool, Bool, Bool, Bool, Bool, Bool).oneOf()
    nondet pn = tuples(Int, Int, Int, Int, Int, Int, Int, Int, Int, Int).oneOf()
    nondet tb = tuples(Bool, Bool, Bool, Bool, Bool, Bool).oneOf()
    nondet tn = tuples(Int, Int, Int, Int, Int, Int, Int, Int, Int, Int).oneOf()
    nondet rb = tuples(Bool, Bool, Bool, Bool, Bool, Bool).oneOf()
    nondet rn = tuples(Int, Int, Int, Int, Int, Int, Int, Int, Int, Int).oneOf()
    nondet built = tuples(Bool, Bool, Bool, Bool, Bool, Bool).oneOf()
    nondet flags = tuples(Bool, Bool, Bool, Bool).oneOf()
    nondet nums = tuples(Int, Int, Int, Int, Int).oneOf()
    nondet kept = 1.to(9).powerset().oneOf()
    val s: State = {
      w:{ s:List({ ver:sv._1, img:sv._2, available:here._5 }, { ver:sv._3, img:sv._4, available:here._6 }), present:List(here._1, here._2, here._3),
          content:List(wn._1, wn._2, wn._3), perm:List(wn._4, wn._5), epoch:wn._6, active:here._4, principal:wn._7 },
      head:headOf(hb, hn), pin:nums._1, pinv:headOf(pb, pn), pending:flags._4, prior:headOf(rb, rn),
      sh:{ on:flags._1, gen:nums._2, base:nums._3, mode:nums._4, target:headOf(tb, tn),
           lit:List(built._1, built._2, built._3), word:List(built._4, built._5, built._6),
           litdone:flags._2, worddone:flags._3 },
      gens:List(1, 2, 3, 4, 5, 6, 7, 8, 9).select(g => g.in(kept)), nextgen:nums._5, visible:List()
    }
    all { cur' = s, prev' = s, inp' = mk("init", 0, 0), status' = "Ok", framedState(s) }
  }

  // Reachability goals: each is violated exactly when the outcome can happen.
  val neverPublish = not(inp.op == "publish" and status == "Ok")
  val neverIncomplete = not(inp.op == "publish" and status == "Incomplete")
  val neverBase = not(inp.op == "publish" and status == "Base")
  val neverGrant = not(inp.op == "publish" and status == "Grant")
  val neverRevoked = not(inp.op == "query" and status == "Revoked")
  val neverStale = not(inp.op == "query" and status == "Stale")
  val neverRefused = not(inp.op == "capture" and status == "Refused")
  val neverSeen = not(inp.op == "query" and status == "Ok" and cur.visible != List())

  // Named witnesses.
  action rebuilt = init.then(act(mk("capture", 0, 0))).then(act(mk("build_lit", 0, 0)))
    .then(act(mk("build_word", 0, 0))).then(act(mk("publish", 0, 0)))

  run publish_run = rebuilt.expect(safe and status == "Ok" and cur.head.gen == 1
    and cur.head.keys == List(true, true, true) and cur.gens == List(1))
  run interrupt_keeps_head_run = init.then(act(mk("capture", 0, 0))).then(act(mk("build_lit", 0, 0)))
    .then(act(mk("interrupt", 0, 0)))
    .expect(safe and not(cur.head.exists) and cur.gens == List(1) and not(cur.sh.on))
  run interrupted_rebuild_retry_run = init.then(act(mk("capture", 0, 0))).then(act(mk("build_lit", 0, 0)))
    .then(act(mk("interrupt", 0, 0))).then(act(mk("capture", 0, 0))).then(act(mk("build_lit", 0, 0)))
    .then(act(mk("build_word", 0, 0))).then(act(mk("publish", 0, 0))).then(act(mk("cleanup", 0, 0)))
    .expect(safe and status == "Ok" and cur.head.gen == 2 and cur.gens == List(2)
      and cur.head.keys == List(true, true, true))
  run partial_publish_run = init.then(act(mk("capture", 0, 0))).then(act(mk("build_lit", 0, 0)))
    .then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Incomplete" and not(cur.head.exists) and cur.gens == List())
  run stale_writer_run = init.then(act(mk("capture", 0, 0))).then(act(mk("build_lit", 0, 0)))
    .then(act(mk("build_word", 0, 0))).then(act(mk("rival", 0, 0))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Base" and cur.head.gen == 2 and cur.gens == List(2))
  run revoked_publish_run = init.then(act(mk("capture", 0, 0))).then(act(mk("build_lit", 0, 0)))
    .then(act(mk("build_word", 0, 0))).then(act(mk("revoke", 0, 0))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Grant" and not(cur.head.exists))
  run query_run = rebuilt.then(act(mk("query", 0, 0)))
    .expect(safe and status == "Ok" and cur.visible == List(1, 2, 3))
  run narrow_query_run = rebuilt.then(act(mk("query", 0, 2)))
    .expect(safe and status == "Ok" and cur.visible == List(2, 3))
  run revoked_query_run = rebuilt.then(act(mk("revoke", 0, 0))).then(act(mk("query", 0, 0)))
    .expect(safe and status == "Revoked" and cur.visible == List())
  run restored_query_run = rebuilt.then(act(mk("revoke", 0, 0))).then(act(mk("restore", 0, 0)))
    .then(act(mk("query", 0, 0)))
    .expect(safe and status == "Stale" and cur.visible == List())
  run stale_query_run = rebuilt.then(act(mk("edit", 0, 0))).then(act(mk("query", 0, 0)))
    .expect(safe and status == "Stale" and cur.visible == List())
  run component_query_run = rebuilt.then(act(mk("edit", 0, 0))).then(act(mk("query", 0, 2)))
    .expect(safe and status == "Ok" and cur.visible == List(2, 3))
  run reader_turnover_run = rebuilt.then(act(mk("pin", 0, 0))).then(act(mk("edit", 0, 0)))
    .then(act(mk("capture", 1, 0))).then(act(mk("build_lit", 0, 0))).then(act(mk("build_word", 0, 0)))
    .then(act(mk("publish", 0, 0))).then(act(mk("cleanup", 0, 0))).then(act(mk("query", 1, 2)))
    .expect(safe and status == "Ok" and cur.gens == List(1, 2) and cur.head.gen == 2
      and cur.pin == 1 and cur.visible == List(2, 3))
  run pinned_reader_stale_run = rebuilt.then(act(mk("pin", 0, 0))).then(act(mk("edit", 0, 0)))
    .then(act(mk("query", 1, 1)))
    .expect(safe and status == "Stale" and cur.visible == List())
  run release_then_cleanup_run = rebuilt.then(act(mk("pin", 0, 0))).then(act(mk("edit", 0, 0)))
    .then(act(mk("capture", 1, 0))).then(act(mk("build_lit", 0, 0))).then(act(mk("build_word", 0, 0)))
    .then(act(mk("publish", 0, 0))).then(act(mk("release", 0, 0))).then(act(mk("cleanup", 0, 0)))
    .then(act(mk("query", 0, 0)))
    .expect(safe and status == "Ok" and cur.gens == List(2) and cur.visible == List(1, 2, 3))
  run tombstone_run = rebuilt.then(act(mk("remove", 1, 0))).then(act(mk("capture", 1, 0)))
    .then(act(mk("build_lit", 0, 0))).then(act(mk("build_word", 0, 0))).then(act(mk("publish", 0, 0)))
    .then(act(mk("query", 0, 0)))
    .expect(safe and status == "Ok" and cur.head.keys == List(true, false, true) and cur.visible == List(1, 3))
  run readd_run = rebuilt.then(act(mk("remove", 1, 0))).then(act(mk("capture", 1, 0)))
    .then(act(mk("build_lit", 0, 0))).then(act(mk("build_word", 0, 0))).then(act(mk("publish", 0, 0)))
    .then(act(mk("add", 1, 0))).then(act(mk("capture", 1, 0))).then(act(mk("build_lit", 0, 0)))
    .then(act(mk("build_word", 0, 0))).then(act(mk("publish", 0, 0))).then(act(mk("query", 0, 0)))
    .expect(safe and status == "Ok" and cur.visible == List(1, 2, 3) and cur.head.gen == 3)
  run rollback_refused_run = rebuilt.then(act(mk("rollback", 0, 0))).then(act(mk("capture", 1, 0)))
    .expect(safe and status == "Refused" and not(cur.sh.on))
  run changed_image_refused_run = rebuilt.then(act(mk("replace", 0, 0))).then(act(mk("capture", 1, 0)))
    .expect(safe and status == "Refused" and not(cur.sh.on))
  run missing_base_run = init.then(act(mk("capture", 1, 0)))
    .expect(safe and status == "Missing" and not(cur.sh.on))
  run empty_corpus_run = init.then(act(mk("regrant", 0, 0))).then(act(mk("regrant", 1, 0)))
    .then(act(mk("capture", 0, 0))).then(act(mk("build_lit", 0, 0))).then(act(mk("build_word", 0, 0)))
    .then(act(mk("publish", 0, 0))).then(act(mk("query", 0, 0)))
    .expect(safe and status == "Ok" and cur.head.keys == none3 and cur.visible == List())
  run metadata_only_advance_run = rebuilt.then(act(mk("regrant", 0, 1))).then(act(mk("capture", 1, 0)))
    .then(act(mk("build_lit", 0, 0))).then(act(mk("build_word", 0, 0))).then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Ok" and cur.head.epoch == 2 and cur.head.keys == List(true, true, true)
      and cur.head.gen == 2)

  action stagedSync = rebuilt.then(act(mk("edit", 0, 0))).then(act(mk("capture", 1, 0)))
    .then(act(mk("build_lit", 0, 0))).then(act(mk("build_word", 0, 0)))
  run flushed_install_run = stagedSync.then(act(mk("publish", 0, 0)))
    .expect(safe and status == "Ok" and not(cur.pending) and cur.head.gen == 2)
  action uncertainSync = stagedSync.then(act(mk("publish", 1, 0)))
  run uncertain_install_run = uncertainSync
    .expect(safe and status == "Uncertain" and cur.pending and cur.prior.gen == 1 and cur.head.gen == 2)
  run uncertain_reopen_run = uncertainSync.then(act(mk("recover", 0, 0))).then(act(mk("query", 0, 0)))
    .expect(safe and status == "Ok" and cur.head.gen == 2 and cur.visible == List(1, 2, 3))
  run uncertain_prior_run = uncertainSync.then(act(mk("recover", 1, 0)))
    .expect(safe and status == "Ok" and cur.head.gen == 1 and cur.gens == List(1, 2))
  run uncertain_new_run = uncertainSync.then(act(mk("recover", 1, 2)))
    .expect(safe and status == "Refused" and cur.visible == List())
    .then(act(mk("recover", 1, 1))).expect(safe and status == "Ok" and cur.head.gen == 2)
  run uncertain_absent_run = init.then(act(mk("capture", 0, 0))).then(act(mk("build_lit", 0, 0)))
    .then(act(mk("build_word", 0, 0))).then(act(mk("publish", 1, 0)))
    .then(act(mk("recover", 1, 0))).expect(safe and status == "Ok" and cur.head == nohead)
  run fault_refused_run = rebuilt.then(act(mk("capture", 0, 0))).then(act(mk("publish", 1, 0)))
    .expect(safe and status == "Incomplete" and cur.head.gen == 1 and not(cur.pending))

  run principal_switch_run = rebuilt.then(act(mk("pin", 0, 0))).then(act(mk("principal", 1, 0)))
    .then(act(mk("query", 0, 0))).expect(safe and status == "Stale")
    .then(act(mk("query", 1, 1))).expect(safe and status == "Stale")
    .then(act(mk("capture", 1, 0))).expect(safe and status == "Refused")
    .then(act(mk("principal", 0, 0))).then(act(mk("query", 1, 0)))
    .expect(safe and status == "Ok" and cur.visible == List(1, 2, 3))
  run uncovered_source_run = init.then(act(mk("source", 1, 0))).then(act(mk("capture", 0, 0)))
    .then(act(mk("build_lit", 0, 0))).then(act(mk("build_word", 0, 0))).then(act(mk("publish", 0, 0)))
    .then(act(mk("pin", 0, 0))).then(act(mk("source", 1, 1))).then(act(mk("query", 0, 0)))
    .expect(safe and status == "Widening").then(act(mk("query", 1, 0)))
    .expect(safe and status == "Widening").then(act(mk("query", 1, 1)))
    .expect(safe and status == "Ok" and cur.visible == List(1))
  run missing_current_source_run = rebuilt.then(act(mk("pin", 0, 0))).then(act(mk("source", 1, 0)))
    .then(act(mk("query", 0, 0))).expect(safe and status == "Stale")
    .then(act(mk("query", 1, 0))).expect(safe and status == "Stale")
    .then(act(mk("query", 0, 1))).expect(safe and status == "Ok" and cur.visible == List(1))
  run zero_version_source_run = init.then(act(mk("rollback", 1, 0))).then(act(mk("capture", 0, 0)))
    .then(act(mk("build_lit", 0, 0))).then(act(mk("build_word", 0, 0))).then(act(mk("publish", 0, 0)))
    .then(act(mk("query", 0, 0))).expect(safe and status == "Ok" and cur.head.s[1].ver == 0)
    .then(act(mk("source", 1, 0))).then(act(mk("query", 0, 0))).expect(safe and status == "Stale")
}
