// Finite transactional model. Two subjects use identical deliveries and
// document identifiers. The selected index is good only for the exact pair
// of policy and audit revisions, including changes below their maxima.
module topic_memory {
  type Request = { op:str, topic:int, delivery:int, policy:int, rev:int, head:int, review:bool, rule:int, text:int }
  type Version = { parent:int, rule:int, text:int }
  type Receipt = { request:Request, revision:int, head:int }
  type Subject = { policy:int, active:bool, rev:int, head:int, versions:List[Version], receipts:List[Receipt] }

  var subjects: List[Subject]
  var input: Request
  var status: str
  var built: List[Subject]
  var visible: List[int]
  var reply: List[int]

  pure val initial = { policy:1, active:true, rev:0, head:0, versions:List({ parent:0, rule:0, text:0 }), receipts:List() }
  pure def request(op: str, topic: int): Request =
    { op:op, topic:topic, delivery:0, policy:1, rev:0, head:0, review:false, rule:0, text:0 }
  pure def edit(topic: int, n: int, rev: int, v: int, rule: int, text: int): Request =
    { ...request("edit", topic), delivery:n, rev:rev, head:v, rule:rule, text:text }
  pure def move(op: str, topic: int, n: int, rev: int, v: int): Request =
    { ...request(op, topic), delivery:n, rev:rev, head:v }

  action init = all {
    subjects' = List(initial, initial), input' = request("init", 0), status' = "Init",
    built' = List(), visible' = List(), reply' = List(),
  }
  pure def current(s: Subject): Version = s.versions[s.head]
  pure def directChild(s: Subject): int =
    s.versions.indices().fold(0, (best, i) =>
      if (i > best and i > 0 and s.versions[i].parent == s.head) i else best)
  pure def exact(a: List[Subject], b: List[Subject]): bool =
    a.length() == b.length() and a == b
  pure def matches(s: List[Subject]): List[int] =
    List(0, 1).select(i => current(s[i]).text == 1)
  pure def decision(s: Subject, r: Request): str = {
    val prior = s.receipts.select(x => x.request.delivery == r.delivery)
    val target = if (r.op == "undo") current(s).parent else directChild(s)
    val rule = if (r.op == "edit") r.rule else s.versions[target].rule
    if (not(s.active) or s.policy != r.policy) "Denied"
    else if (prior.length() > 0)
      if (prior[0].request == r) "Replay" else "Conflict"
    else if (s.rev != r.rev or s.head != r.head) "Stale"
    else if (r.op != "edit" and target == 0) "Missing"
    else if (r.review and rule != current(s).rule) "Denied"
    else "Ok"
  }

  action write(r: Request): bool = {
    val s = subjects[r.topic]
    val result = decision(s, r)
    val old = s.receipts.select(x => x.request.delivery == r.delivery)
    val selected = if (r.op == "edit") s.versions.length()
      else if (r.op == "undo") current(s).parent else directChild(s)
    val receipt = { request:r, revision:s.rev + 1, head:selected }
    val updated = { ...s, rev:s.rev + 1, head:selected, receipts:s.receipts.append(receipt),
      versions: if (r.op == "edit") s.versions.append({ parent:s.head, rule:r.rule, text:r.text }) else s.versions }
    all {
      subjects' = if (result == "Ok") subjects.replaceAt(r.topic, updated) else subjects,
      input' = r, status' = result, built' = built, visible' = List(),
      reply' = if (result == "Ok") List(receipt.head, receipt.revision)
               else if (result == "Replay") List(old[0].head, old[0].revision) else List(),
    }
  }
  action policy(i: int, active: bool): bool = {
    val prev = subjects[i]
    all {
      subjects' = subjects.replaceAt(i, { ...prev, active:active, policy:prev.policy + 1 }),
      input' = { ...request(if (active) "resume" else "pause", i), policy:prev.policy },
      built' = built, status' = "Ok", visible' = List(), reply' = List(),
    }
  }
  action rebuild = all {
    subjects' = subjects, input' = request("rebuild", 0),
    built' = subjects, status' = "Ok", visible' = List(), reply' = List(),
    subjects.select(s => s.active).length() == 2,
  }
  action query = {
    val allowed = exact(built, subjects) and subjects.select(s => s.active).length() == 2
    all {
      subjects' = subjects, input' = request("query", 0),
      status' = if (allowed) "Ok" else "Stale",
      built' = built, visible' = if (allowed) matches(subjects) else List(), reply' = List(),
    }
  }

  val safe = subjects.select(s => s.rev == s.receipts.length() and s.head < s.versions.length()).length() == 2 and
    (visible.length() == 0 or (input.op == "query" and exact(built, subjects) and visible == matches(subjects)))

  action step = {
    nondet i = 0.to(1).oneOf()
    nondet n = 1.to(4).oneOf()
    nondet rule = 0.to(1).oneOf()
    nondet v = 0.to(5).oneOf()
    val s = subjects[i]
    any {
      write({ ...edit(i, n, s.rev, s.head, rule, 1), policy:s.policy }),
      write({ ...edit(i, n, s.rev, s.head, rule, 0), policy:s.policy, review:true }),
      write({ ...move("undo", i, n, s.rev, v), policy:s.policy }),
      write({ ...move("redo", i, n, s.rev, s.head), policy:s.policy }),
      policy(i, not(s.active)), rebuild, query,
    }
  }

  run scoped_run = init
    .then(write(edit(0, 1, 0, 0, 1, 0)))
    .then(write(edit(1, 1, 0, 0, 1, 0)))
    .then(write(edit(0, 2, 1, 1, 1, 1)))
    .then(write(edit(1, 2, 1, 1, 1, 1)))
    .then(rebuild)
    .then(query.expect(visible == List(0, 1)))
    .then(write(move("undo", 0, 3, 2, 2)))
    .then(query.expect(status == "Stale" and visible == List()))
    .then(rebuild)
    .then(query.expect(visible == List(1)))
    .then(write(move("redo", 0, 4, 3, 1)))
    .then(write(move("undo", 0, 5, 2, 2)).expect(status == "Stale"))
    .then(write(edit(0, 2, 1, 1, 1, 1)).expect(status == "Replay" and reply == List(2, 2)))
    .then(write({ ...edit(0, 5, 4, 2, 0, 1), review:true }).expect(status == "Denied"))
    .then(policy(0, false))
    .then(write(edit(0, 2, 1, 1, 1, 1)).expect(status == "Denied"))
    .then(query.expect(status == "Stale" and safe))
}
