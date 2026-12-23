// Quint model of one `noko storage` attempt (docs/migration/noko-storage-soko.md).
//
// It covers grant issue and renewal, revocation, one request, the single start
// decision, cancellation and completion. Every action records its name and
// inputs in the post state and sets `accepted`. A refused action leaves every
// protected variable unchanged. `dec` is the start decision of the current
// action and is "None" for every other action.
//
// Names are symbolic strings of a closed alphabet. The model defines ownership
// and validity on segment lists. It never compares bytes. The replay in
// odin/storage/replay passes the same strings to the production decision.
//
// `safe` is written from the design text over the recorded state and does not
// call the transitions.
module storage {
  var op: str
  var accepted: bool
  var dec: str
  var inOk: bool
  // the request, recorded by begin
  var rVerb: str
  var rKey: str
  var rBucket: str
  var rOwner: int
  var rGen: int
  var rLen: int
  var rLimit: int
  // the grant, recorded by issue and revoke
  var gLive: bool
  var gGen: int
  var gMask: int
  var gMax: int
  // the attempt
  var phase: str
  var stopped: bool
  var starts: int
  var startGen: int
  var outcome: str

  // The trusted grant is fixed apart from the generation, effects and bound.
  val GRANT_BUCKET = "b"
  val GRANT_OWNER = 7
  val GRANT_PREFIX = ["a"]
  val CEILING = 1048576
  val MAX_PAGE = 100

  // ---------------------------------------------------------------------
  // Definitions on segment lists, independent of the transitions
  // ---------------------------------------------------------------------

  def segsOf(k: str): List[str] =
    if (k == "a/x") ["a", "x"]
    else if (k == "a/x/y") ["a", "x", "y"]
    else if (k == "ab/x") ["ab", "x"]
    else if (k == "a") ["a"]
    else if (k == "b/x") ["b", "x"]
    else if (k == "a/../b") ["a", "..", "b"]
    else if (k == "a/.soko") ["a", ".soko"]
    else if (k == "a/") ["a"]
    else if (k == "a/b/") ["a", "b"]
    else if (k == "ab/") ["ab"]
    else []

  def isDirName(k: str): bool = Set("a/", "a/b/", "ab/").contains(k)

  def segOk(s: str): bool = s != "" and s != "." and s != ".." and s != ".soko"

  def segsOk(l: List[str]): bool = l.length() > 0 and l.indices().forall(i => segOk(l.nth(i)))

  // A key is a file name, a listing prefix is a directory name.
  def nameOk(verb: str, k: str): bool = segsOk(segsOf(k)) and (isDirName(k) == (verb == "list"))

  // Strict segment prefix. A listing prefix may equal the grant prefix.
  def ownsSegs(p: List[str], k: List[str], strict: bool): bool =
    k.length() >= p.length() and (not(strict) or k.length() > p.length()) and k.slice(0, p.length()) == p

  def verbBit(v: str): int =
    if (v == "put") 1 else if (v == "get") 2 else if (v == "head") 4 else if (v == "list") 8 else 16

  def hasVerb(mask: int, v: str): bool = (mask / verbBit(v)) % 2 == 1

  def cap(mx: int): int = if (mx < 0) 0 else if (mx > CEILING) CEILING else mx

  def lengthOk(verb: str, len: int, mx: int): bool =
    if (verb == "put") len >= 0 and len <= cap(mx) else len == 0

  def limitOk(verb: str, lim: int): bool =
    if (verb == "list") lim >= 1 and lim <= MAX_PAGE else lim == 0

  // All grant side conditions of one request, without any attempt state.
  def authorized(live: bool, gen: int, mask: int, mx: int,
                 verb: str, k: str, bucket: str, owner: int, rg: int, len: int, lim: int): bool = all {
    live,
    owner == GRANT_OWNER,
    gen == rg,
    bucket == GRANT_BUCKET,
    hasVerb(mask, verb),
    nameOk(verb, k),
    ownsSegs(GRANT_PREFIX, segsOf(k), verb != "list"),
    lengthOk(verb, len, mx),
    limitOk(verb, lim),
  }

  // The refusal reason, in the order of the design. Allow only when authorized.
  def admitDecision(live: bool, gen: int, mask: int, mx: int,
                    verb: str, k: str, bucket: str, owner: int, rg: int, len: int, lim: int): str =
    if (not(live)) "Not_Live"
    else if (owner != GRANT_OWNER) "Wrong_Owner"
    else if (gen != rg) "Wrong_Generation"
    else if (bucket != GRANT_BUCKET) "Wrong_Bucket"
    else if (not(hasVerb(mask, verb))) "Verb_Denied"
    else if (not(nameOk(verb, k))) "Bad_Name"
    else if (not(ownsSegs(GRANT_PREFIX, segsOf(k), verb != "list"))) "Outside_Prefix"
    else if (verb == "put" and len < 0) "Bad_Length"
    else if (verb == "put" and len > cap(mx)) "Too_Large"
    else if (verb != "put" and len != 0) "Bad_Length"
    else if (not(limitOk(verb, lim))) "Bad_Limit"
    else "Allow"

  def startDecision: str =
    if (stopped) "Stopped"
    else if (starts != 0) "Already_Started"
    else admitDecision(gLive, gGen, gMask, gMax, rVerb, rKey, rBucket, rOwner, rGen, rLen, rLimit)

  // ---------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------

  // Every protected variable is set here, so a refusal passes the old values.
  action commit(o: str, acc: bool, d: str, ok: bool,
                live: bool, gen: int, mask: int, mx: int,
                ph: str, st: bool, sn: int, sg: int, out: str): bool = all {
    op' = o,
    accepted' = acc,
    dec' = d,
    inOk' = ok,
    gLive' = live,
    gGen' = gen,
    gMask' = mask,
    gMax' = mx,
    phase' = ph,
    stopped' = st,
    starts' = sn,
    startGen' = sg,
    outcome' = out,
  }

  // A refusal: the same state, the action name and its decision.
  action rej(o: str, d: str, ok: bool): bool = all {
    commit(o, false, d, ok, gLive, gGen, gMask, gMax, phase, stopped, starts, startGen, outcome),
    rVerb' = rVerb,
    rKey' = rKey,
    rBucket' = rBucket,
    rOwner' = rOwner,
    rGen' = rGen,
    rLen' = rLen,
    rLimit' = rLimit,
  }

  action keepRequest(o: str, acc: bool, d: str, ok: bool,
                     live: bool, gen: int, mask: int, mx: int,
                     ph: str, st: bool, sn: int, sg: int, out: str): bool = all {
    commit(o, acc, d, ok, live, gen, mask, mx, ph, st, sn, sg, out),
    rVerb' = rVerb,
    rKey' = rKey,
    rBucket' = rBucket,
    rOwner' = rOwner,
    rGen' = rGen,
    rLen' = rLen,
    rLimit' = rLimit,
  }

  action init: bool = all {
    commit("init", true, "None", false, false, 0, 0, 0, "None", false, 0, 0, "None"),
    rVerb' = "get",
    rKey' = "a/x",
    rBucket' = "b",
    rOwner' = 7,
    rGen' = 0,
    rLen' = 0,
    rLimit' = 0,
  }

  // A new generation. The mask holds put=1 get=2 head=4 list=8 delete=16.
  action issue(mask: int, mx: int): bool =
    keepRequest("issue", true, "None", false, true, gGen + 1, mask, mx, phase, stopped, starts, startGen, outcome)

  // The grant channel closed. The generation stays dead until a fresh issue.
  action revoke: bool =
    if (gLive) keepRequest("revoke", true, "None", false, false, gGen, gMask, gMax, phase, stopped, starts, startGen, outcome)
    else rej("revoke", "None", false)

  // One new attempt with its request. Earlier attempt state is dropped.
  action begin(verb: str, k: str, bucket: str, owner: int, gen: int, len: int, lim: int): bool = all {
    commit("begin", true, "None", false, gLive, gGen, gMask, gMax, "Open", false, 0, 0, "None"),
    rVerb' = verb,
    rKey' = k,
    rBucket' = bucket,
    rOwner' = owner,
    rGen' = gen,
    rLen' = len,
    rLimit' = lim,
  }

  // The single start decision. Only an admitted first start counts.
  action start: bool =
    if (phase == "None") rej("start", "None", false)
    else if (startDecision == "Allow")
      keepRequest("start", true, "Allow", false, gLive, gGen, gMask, gMax, "Started", stopped, 1, gGen, outcome)
    else rej("start", startDecision, false)

  action cancel: bool =
    if (phase == "Open" or phase == "Started")
      keepRequest("cancel", true, "None", false, gLive, gGen, gMask, gMax, "Stopped", true, starts, startGen, outcome)
    else rej("cancel", "None", false)

  // The late result of the worker. It is visible only for a live, matching,
  // uncancelled started attempt. Everything else is suppressed.
  action complete(ok: bool): bool =
    if (starts == 1 and (phase == "Started" or phase == "Stopped")) {
      val fresh = phase == "Started" and gLive and gGen == rGen and startGen == gGen
      keepRequest("complete", true, "None", ok, gLive, gGen, gMask, gMax, "Done", stopped, starts, startGen,
                  if (not(fresh)) "Suppressed" else if (ok) "Success" else "Failed")
    } else rej("complete", "None", ok)

  action stepIssue: bool = {
    nondet mask = Set(0, 2, 31).oneOf()
    nondet mx = Set(5, 2000000).oneOf()
    all {
      gGen < 3,
      issue(mask, mx),
    }
  }

  action stepBegin: bool = {
    nondet verb = Set("put", "get", "head", "list", "delete").oneOf()
    nondet k = Set("a/x", "a/x/y", "ab/x", "a", "b/x", "a/../b", "a/.soko", "a/", "a/b/", "ab/").oneOf()
    nondet bucket = Set("b", "c").oneOf()
    nondet owner = Set(7, 8).oneOf()
    nondet gen = Set(1, 2, 3).oneOf()
    nondet len = Set(-1, 0, 5, 6, 1048576, 1048577).oneOf()
    nondet lim = Set(0, 1, 100, 101).oneOf()
    begin(verb, k, bucket, owner, gen, len, lim)
  }

  action stepComplete: bool = {
    nondet ok = Set(true, false).oneOf()
    complete(ok)
  }

  action step: bool = any {
    stepIssue,
    revoke,
    stepBegin,
    start,
    cancel,
    stepComplete,
  }

  // ---------------------------------------------------------------------
  // Invariant, from the design text over the recorded state
  // ---------------------------------------------------------------------

  val grantOk = authorized(gLive, gGen, gMask, gMax, rVerb, rKey, rBucket, rOwner, rGen, rLen, rLimit)

  val safe = all {
    gGen >= 0 and gGen <= 3,
    // at most one start per attempt
    starts == 0 or starts == 1,
    starts == 1 implies (startGen == rGen and startGen >= 1 and startGen <= gGen and phase != "None" and phase != "Open"),
    // no unauthorized start, at the step it happens
    (op == "start" and accepted) implies (grantOk and starts == 1 and not(stopped) and phase == "Started" and dec == "Allow"),
    op == "start" implies (accepted == (dec == "Allow")),
    // a denial other than the attempt state means no authorization
    (op == "start" and not(accepted) and dec != "Stopped" and dec != "Already_Started" and dec != "None")
      implies not(grantOk),
    (op == "start" and not(accepted) and dec == "Already_Started") implies starts == 1,
    (op == "start" and not(accepted) and dec == "Stopped") implies stopped,
    op != "start" implies dec == "None",
    // no stale success
    (op == "complete" and accepted and outcome == "Success")
      implies (gLive and gGen == rGen and startGen == gGen and not(stopped) and starts == 1 and inOk),
    outcome == "Success" implies (starts == 1 and startGen == rGen and not(stopped)),
    outcome == "Failed" implies (starts == 1 and not(stopped)),
    (phase == "Done") == (outcome != "None"),
    outcome != "None" implies starts == 1,
    // cancellation
    (phase == "Stopped") implies stopped,
    stopped implies (phase == "Stopped" or phase == "Done"),
    (op == "cancel" and accepted) implies (stopped and phase == "Stopped"),
    // grant
    (op == "issue") implies (accepted and gLive),
    (op == "revoke" and accepted) implies not(gLive),
    (op == "init") implies (accepted and phase == "None" and not(gLive) and gGen == 0 and starts == 0 and outcome == "None"),
    phase == "None" implies (starts == 0 and not(stopped) and outcome == "None"),
  }

  // ---------------------------------------------------------------------
  // Deterministic witnesses
  // ---------------------------------------------------------------------

  run put_run = init.then(issue(31, 5))
    .then(begin("put", "a/x", "b", 7, 1, 5, 0))
    .then(start).expect(accepted and dec == "Allow" and starts == 1 and phase == "Started" and safe)
    .then(complete(true)).expect(outcome == "Success" and phase == "Done" and safe)

  run get_run = init.then(issue(31, 5))
    .then(begin("get", "a/x/y", "b", 7, 1, 0, 0))
    .then(start).expect(accepted and dec == "Allow" and starts == 1 and safe)
    .then(complete(true)).expect(outcome == "Success" and safe)

  run head_run = init.then(issue(4, 5))
    .then(begin("head", "a/x", "b", 7, 1, 0, 0))
    .then(start).expect(accepted and dec == "Allow" and safe)
    .then(complete(true)).expect(outcome == "Success" and safe)

  run list_run = init.then(issue(8, 5))
    .then(begin("list", "a/b/", "b", 7, 1, 0, 100))
    .then(start).expect(accepted and dec == "Allow" and safe)
    .then(complete(true)).expect(outcome == "Success" and safe)
    .then(begin("list", "a/", "b", 7, 1, 0, 1))
    .then(start).expect(accepted and dec == "Allow" and safe)

  run delete_run = init.then(issue(16, 5))
    .then(begin("delete", "a/x", "b", 7, 1, 0, 0))
    .then(start).expect(accepted and dec == "Allow" and safe)
    .then(complete(true)).expect(outcome == "Success" and safe)

  run sibling_run = init.then(issue(31, 5))
    .then(begin("get", "ab/x", "b", 7, 1, 0, 0))
    .then(start).expect(not(accepted) and dec == "Outside_Prefix" and starts == 0 and safe)
    .then(begin("get", "a", "b", 7, 1, 0, 0))
    .then(start).expect(not(accepted) and dec == "Outside_Prefix" and starts == 0 and safe)
    .then(begin("get", "b/x", "b", 7, 1, 0, 0))
    .then(start).expect(not(accepted) and dec == "Outside_Prefix" and starts == 0 and safe)
    .then(begin("list", "ab/", "b", 7, 1, 0, 1))
    .then(start).expect(not(accepted) and dec == "Outside_Prefix" and starts == 0 and safe)

  run denials_run = init.then(issue(2, 5))
    .then(begin("put", "a/x", "b", 7, 1, 1, 0))
    .then(start).expect(not(accepted) and dec == "Verb_Denied" and starts == 0)
    .then(begin("get", "a/x", "c", 7, 1, 0, 0))
    .then(start).expect(not(accepted) and dec == "Wrong_Bucket" and starts == 0)
    .then(begin("get", "a/x", "b", 8, 1, 0, 0))
    .then(start).expect(not(accepted) and dec == "Wrong_Owner" and starts == 0)
    .then(begin("get", "a/../b", "b", 7, 1, 0, 0))
    .then(start).expect(not(accepted) and dec == "Bad_Name" and starts == 0)
    .then(begin("get", "a/.soko", "b", 7, 1, 0, 0))
    .then(start).expect(not(accepted) and dec == "Bad_Name" and starts == 0)
    .then(begin("get", "a/", "b", 7, 1, 0, 0))
    .then(start).expect(not(accepted) and dec == "Bad_Name" and starts == 0)
    .then(begin("get", "a/x", "b", 7, 1, 1, 0))
    .then(start).expect(not(accepted) and dec == "Bad_Length" and starts == 0)
    .then(begin("get", "a/x", "b", 7, 1, 0, 1))
    .then(start).expect(not(accepted) and dec == "Bad_Limit" and starts == 0 and safe)

  run exact_bound_run = init.then(issue(31, 5))
    .then(begin("put", "a/x", "b", 7, 1, 5, 0))
    .then(start).expect(accepted and dec == "Allow" and safe)
    .then(begin("put", "a/x", "b", 7, 1, 6, 0))
    .then(start).expect(not(accepted) and dec == "Too_Large" and starts == 0)
    .then(begin("put", "a/x", "b", 7, 1, -1, 0))
    .then(start).expect(not(accepted) and dec == "Bad_Length" and starts == 0)
    .then(issue(31, 2000000))
    .then(begin("put", "a/x", "b", 7, 2, 1048576, 0))
    .then(start).expect(accepted and dec == "Allow" and safe)
    .then(begin("put", "a/x", "b", 7, 2, 1048577, 0))
    .then(start).expect(not(accepted) and dec == "Too_Large" and starts == 0 and safe)

  run limit_run = init.then(issue(8, 5))
    .then(begin("list", "a/", "b", 7, 1, 0, 101))
    .then(start).expect(not(accepted) and dec == "Bad_Limit" and starts == 0)
    .then(begin("list", "a/", "b", 7, 1, 0, 0))
    .then(start).expect(not(accepted) and dec == "Bad_Limit" and starts == 0)
    .then(begin("list", "a/", "b", 7, 1, 0, 100))
    .then(start).expect(accepted and dec == "Allow" and safe)

  run revoke_before_start_run = init.then(issue(31, 5))
    .then(begin("get", "a/x", "b", 7, 1, 0, 0))
    .then(revoke).expect(accepted and not(gLive))
    .then(start).expect(not(accepted) and dec == "Not_Live" and starts == 0 and safe)
    .then(revoke).expect(not(accepted))

  run cancel_before_start_run = init.then(issue(31, 5))
    .then(begin("get", "a/x", "b", 7, 1, 0, 0))
    .then(cancel).expect(accepted and stopped and phase == "Stopped")
    .then(start).expect(not(accepted) and dec == "Stopped" and starts == 0 and safe)

  run cancel_after_start_run = init.then(issue(31, 5))
    .then(begin("put", "a/x", "b", 7, 1, 5, 0))
    .then(start).expect(accepted and starts == 1)
    .then(cancel).expect(accepted and stopped and starts == 1 and phase == "Stopped")
    .then(complete(true)).expect(accepted and outcome == "Suppressed" and safe)
    .then(start).expect(not(accepted) and dec == "Stopped" and starts == 1 and safe)

  run double_start_run = init.then(issue(31, 5))
    .then(begin("get", "a/x", "b", 7, 1, 0, 0))
    .then(start).then(start)
    .expect(not(accepted) and dec == "Already_Started" and starts == 1 and safe)

  run stale_after_renewal_run = init.then(issue(31, 5))
    .then(begin("put", "a/x", "b", 7, 1, 5, 0))
    .then(start).expect(accepted and startGen == 1)
    .then(issue(31, 5)).expect(gGen == 2 and starts == 1)
    .then(complete(true)).expect(accepted and outcome == "Suppressed" and safe)
    .then(begin("put", "a/x", "b", 7, 1, 5, 0))
    .then(start).expect(not(accepted) and dec == "Wrong_Generation" and starts == 0 and safe)

  run failed_completion_run = init.then(issue(31, 5))
    .then(begin("get", "a/x", "b", 7, 1, 0, 0))
    .then(start)
    .then(complete(false)).expect(accepted and outcome == "Failed" and safe)
    .then(complete(true)).expect(not(accepted) and outcome == "Failed" and safe)
    .then(cancel).expect(not(accepted))

  run revoke_after_start_run = init.then(issue(31, 5))
    .then(begin("get", "a/x", "b", 7, 1, 0, 0))
    .then(start)
    .then(revoke)
    .then(complete(true)).expect(accepted and outcome == "Suppressed" and safe)

  run idle_run = init.then(start).expect(not(accepted) and dec == "None" and phase == "None")
    .then(cancel).expect(not(accepted))
    .then(complete(true)).expect(not(accepted) and safe)
}
