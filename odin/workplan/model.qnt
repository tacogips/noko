// Independent finite model of odin/workplan decide. It never reads the
// implementation. odin/workplan/replay feeds each recorded input to the
// production decide and compares tag, payload, reason, expected version and
// the cumulative dispatch count after every step.
//
// Operation tags follow workplan.Operation: 0 register 1 create 2 retitle
// 3 move 4 locate 5 unlocate 6 status 7 link 8 comment 9 promote 10 list
// 11 lanes 12 show, 23 unlink 24 depend 25 undepend 26 unblock; 13 marks the
// initial state. The signed handover edits 13..19 and the reads 20..22 are not
// modelled here. ext selects the external form of a link: 0 task edge 1 drone
// 2 note, with target tgt 1 or 2. Binding 0 absent 1 local
// 2 other. Grant 0 absent 1 unknown 2 named. Ref 0 none 1 absent 2 foreign
// 3 local. Comment ref 0 none 1 absent 2 foreign 3 open 4 promoted.
// t1 and t2 are the first and second referenced identifiers: create kind and
// parent, retitle task, move/locate/unlocate task and parent, status task,
// link and unlink from and to, comment task and reply, promote task and comment,
// show task, depend and undepend task and required, unblock task, external task.
module model {
  type Input = {
    op: int, store: bool, profile: int, target: int, write: bool,
    grant: int, gop: int, gtopic: int, hasExp: bool, exp: int,
    topic: int, ver: int, registered: bool,
    ra: int, rb: int, rc: int, rr: int,
    t1: int, t2: int, rev: int, st: int, ext: int, tgt: int
  }
  type Out = {
    kind: str, why: str, op: int, cmd: str, exp: int,
    tp: int, p1: int, p2: int, rev: int, st: int, xk: int, xt: int
  }

  var inp: Input
  var out: Out
  var dispatches: int

  pure val out0: Out = { kind:"none", why:"None", op:13, cmd:"", exp:0, tp:0, p1:0, p2:0, rev:0, st:0, xk:0, xt:0 }
  pure val in0: Input = {
    op:13, store:false, profile:0, target:0, write:false, grant:0, gop:0, gtopic:0, hasExp:false, exp:0,
    topic:1, ver:0, registered:false, ra:0, rb:0, rc:0, rr:0, t1:0, t2:0, rev:0, st:0, ext:0, tgt:0
  }

  pure val OPS = 0.to(12).union(23.to(26))
  pure def isEdit(op: int): bool = op <= 9 or (op >= 23 and op <= 26)
  // Another edit, for a grant that names the wrong operation.
  pure def otherEdit(op: int): int = if (op == 9) 23 else if (op == 26) 0 else op + 1
  pure def isExternal(a: Input): bool = a.op == 7 and a.ext != 0
  pure def cmdOf(a: Input): str = if (isExternal(a)) "Add_External" else cmdName(a.op)
  pure def cmdName(op: int): str =
    if (op == 0) "Register_Topic" else if (op == 1) "Create" else if (op == 2) "Retitle"
    else if (op == 3) "Move" else if (op == 4) "Locate" else if (op == 5) "Unlocate"
    else if (op == 6) "Set_Status" else if (op == 7) "Add_Link" else if (op == 8) "Add_Comment"
    else if (op == 9) "Promote" else if (op == 23) "Remove_Link" else if (op == 24) "Add_Dependency"
    else if (op == 25) "Remove_Dependency" else "Unblock"
  pure def hasTopic(op: int): bool = Set(0, 1, 7, 9, 23, 24, 25).contains(op)
  // Commands that carry a second identifier.
  pure def hasSecond(a: Input): bool = not(Set(0, 2, 6, 26).contains(a.op)) and not(isExternal(a))

  pure def admit(a: Input): str =
    if (not(a.store)) "Denied_Store"
    else if (not(isEdit(a.op)))
      (if (a.write or a.profile != 0 or a.target != 0 or a.grant != 0 or a.hasExp) "Write_On_Read" else "None")
    else if (a.profile != 1) "Denied_Profile"
    else if (a.target != 1) "Denied_Target"
    else if (not(a.write)) "Denied_Write"
    else if (a.grant != 2 or a.gop != a.op) "Denied_Operation"
    else if (a.gtopic != a.topic) "Denied_Topic"
    else if (not(a.hasExp)) "Denied_Version"
    else "None"

  pure def refRefusal(r: int): str =
    if (r == 1) "Missing_Task" else if (r == 2) "Scope_Mismatch" else "None"

  pure def refuse(op: int, why: str): Out = { ...out0, kind:"reject", why:why, op:op }

  pure def decide(a: Input): Out = {
    val adm = admit(a)
    if (adm != "None") refuse(a.op, adm)
    else if (not(isEdit(a.op))) { ...out0, kind:"query", op:a.op, tp:a.topic, p1:(if (a.op == 12) a.t1 else 0) }
    else if (a.ver != a.exp) refuse(a.op, "Stale_Store")
    else if (a.op != 0 and a.op != 1 and not(a.registered)) refuse(a.op, "Missing_Topic")
    else if (refRefusal(a.ra) != "None") refuse(a.op, refRefusal(a.ra))
    else if (refRefusal(a.rb) != "None") refuse(a.op, refRefusal(a.rb))
    else if (a.op == 8 and a.rr == 1) refuse(a.op, "Missing_Comment")
    else if (a.op == 8 and a.rr == 2) refuse(a.op, "Scope_Mismatch")
    else if (a.op == 9 and (a.rc == 0 or a.rc == 1)) refuse(a.op, "Missing_Comment")
    else if (a.op == 9 and a.rc == 2) refuse(a.op, "Scope_Mismatch")
    else if (a.op == 9 and a.rc == 4) refuse(a.op, "Already_Promoted")
    else {
      kind:"dispatch", why:"None", op:a.op, cmd:cmdOf(a), exp:a.exp,
      tp:(if (hasTopic(a.op)) a.topic else 0),
      p1:(if (a.op == 0) 0 else a.t1), p2:(if (hasSecond(a)) a.t2 else 0),
      rev:(if (a.op == 6 or a.op == 26) a.rev else 0), st:(if (a.op == 6) a.st else 0),
      xk:(if (isExternal(a)) a.ext else 0), xt:(if (isExternal(a)) a.tgt else 0)
    }
  }

  action init = all { inp' = in0, out' = out0, dispatches' = 0 }
  action act(a: Input): bool = {
    val d = decide(a)
    all { inp' = a, out' = d, dispatches' = dispatches + (if (d.kind == "dispatch") 1 else 0) }
  }

  // Fully granted input for an operation: every check passes.
  pure def clean(op: int): Input = {
    op:op, store:true, profile:(if (isEdit(op)) 1 else 0), target:(if (isEdit(op)) 1 else 0),
    write:isEdit(op), grant:(if (isEdit(op)) 2 else 0), gop:(if (isEdit(op)) op else 0),
    gtopic:1, hasExp:isEdit(op), exp:(if (isEdit(op)) 3 else 0),
    topic:1, ver:3, registered:true, ra:3, rb:3, rc:3, rr:0, t1:1, t2:2, rev:0, st:2, ext:0, tgt:0
  }

  action step = {
    nondet op = OPS.oneOf()
    nondet noise = 0.to(19).oneOf()
    nondet topic = 1.to(2).oneOf()
    nondet ver = 0.to(5).oneOf()
    nondet t1 = 0.to(3).oneOf()
    nondet t2 = 0.to(3).oneOf()
    nondet ra = 0.to(3).oneOf()
    nondet rb = 0.to(3).oneOf()
    nondet rc = 0.to(4).oneOf()
    nondet rr = 0.to(4).oneOf()
    nondet reg = 0.to(5).oneOf()
    nondet st = 0.to(10).oneOf()
    nondet rev = 0.to(2).oneOf()
    nondet ext = 0.to(2).oneOf()
    nondet tgt = 1.to(2).oneOf()
    val edit = isEdit(op)
    // Clean most of the time; each noise value breaks exactly one thing.
    val dirty = noise >= 8
    act({
      op:op, store:(not(dirty and noise == 8)),
      profile:(if (edit) (if (dirty and noise == 9) 2 else if (dirty and noise == 10) 0 else 1)
               else (if (dirty and noise == 9) 1 else 0)),
      target:(if (edit) (if (dirty and noise == 11) 2 else 1) else 0),
      write:(if (edit) not(dirty and noise == 12) else (dirty and noise == 10)),
      grant:(if (edit) (if (dirty and noise == 13) 1 else 2) else 0),
      gop:(if (edit) (if (dirty and noise == 14) otherEdit(op) else op) else 0),
      gtopic:(if (edit and dirty and noise == 15) 3 - topic else topic),
      hasExp:(if (edit) not(dirty and noise == 16) else (dirty and noise == 11)),
      exp:(if (edit and dirty and noise == 17) ver + 1 else ver),
      topic:topic, ver:ver, registered:(reg != 0), ra:ra, rb:rb, rc:rc, rr:rr,
      t1:t1, t2:t2, rev:rev, st:st,
      ext:(if (op == 7) ext else 0), tgt:(if (op == 7) tgt else 0)
    })
  }

  // Safety: a dispatch implies every grant, the matching command and the
  // current version; reads never dispatch; one dispatch at most per step.
  val safe = and {
    out.kind == "dispatch" implies and {
      isEdit(inp.op), inp.store, inp.write, inp.profile == 1, inp.target == 1,
      inp.grant == 2, inp.gop == inp.op, inp.gtopic == inp.topic, inp.hasExp,
      inp.exp == inp.ver, out.exp == inp.exp, out.op == inp.op, out.cmd == cmdOf(inp),
      (out.xk != 0) == (out.cmd == "Add_External"), (out.cmd == "Unblock") implies out.rev == inp.rev
    },
    not(isEdit(inp.op)) implies out.kind != "dispatch",
    out.kind == "query" implies not(isEdit(inp.op)),
    out.kind == "reject" implies out.why != "None",
    dispatches >= 0
  }

  // Named witnesses: every tag and every refusal class appears here.
  action once(op: int): bool = init.then(act(clean(op)))
  run register_run = once(0).expect(out.kind == "dispatch" and out.cmd == "Register_Topic" and dispatches == 1)
  run create_run = once(1).expect(out.kind == "dispatch" and out.cmd == "Create" and out.p2 == 2)
  run retitle_run = once(2).expect(out.kind == "dispatch" and out.cmd == "Retitle" and out.p1 == 1)
  run move_run = once(3).expect(out.kind == "dispatch" and out.cmd == "Move" and out.p2 == 2)
  run locate_run = once(4).expect(out.kind == "dispatch" and out.cmd == "Locate")
  run unlocate_run = once(5).expect(out.kind == "dispatch" and out.cmd == "Unlocate")
  run status_run = once(6).expect(out.kind == "dispatch" and out.cmd == "Set_Status" and out.st == 2)
  run link_run = once(7).expect(out.kind == "dispatch" and out.cmd == "Add_Link" and out.p2 == 2)
  run comment_run = once(8).expect(out.kind == "dispatch" and out.cmd == "Add_Comment")
  run promote_run = once(9).expect(out.kind == "dispatch" and out.cmd == "Promote")
  run unlink_run = once(23).expect(out.kind == "dispatch" and out.cmd == "Remove_Link" and out.tp == 1 and out.p1 == 1 and out.p2 == 2)
  run depend_run = once(24).expect(out.kind == "dispatch" and out.cmd == "Add_Dependency" and out.tp == 1 and out.p1 == 1 and out.p2 == 2)
  run undepend_run = once(25).expect(out.kind == "dispatch" and out.cmd == "Remove_Dependency" and out.tp == 1 and out.p1 == 1 and out.p2 == 2)
  run unblock_run = init.then(act({ ...clean(26), rev:2 })).expect(out.kind == "dispatch" and out.cmd == "Unblock" and out.p1 == 1 and out.p2 == 0 and out.rev == 2)
  run external_drone_run = init.then(act({ ...clean(7), ext:1, tgt:1 })).expect(out.cmd == "Add_External" and out.tp == 1 and out.p1 == 1 and out.p2 == 0 and out.xk == 1 and out.xt == 1)
  run external_note_run = init.then(act({ ...clean(7), ext:2, tgt:2 })).expect(out.cmd == "Add_External" and out.xk == 2 and out.xt == 2)
  run external_needs_link_grant_run = init.then(act({ ...clean(7), ext:1, tgt:1, gop:8 })).expect(out.why == "Denied_Operation" and dispatches == 0)
  run stale_depend_run = init.then(act({ ...clean(24), exp:2, ra:1 })).expect(out.why == "Stale_Store" and dispatches == 0)
  run foreign_required_run = init.then(act({ ...clean(24), rb:2 })).expect(out.why == "Scope_Mismatch" and dispatches == 0)
  run missing_unblock_run = init.then(act({ ...clean(26), ra:1 })).expect(out.why == "Missing_Task" and dispatches == 0)
  run list_run = init.then(act(clean(10))).expect(out.kind == "query" and out.op == 10 and dispatches == 0)
  run lanes_run = init.then(act(clean(11))).expect(out.kind == "query" and out.op == 11)
  run show_run = init.then(act(clean(12))).expect(out.kind == "query" and out.op == 12 and out.p1 == 1)

  run denied_store_run = init.then(act({ ...clean(2), store:false })).expect(out.why == "Denied_Store")
  run denied_profile_run = init.then(act({ ...clean(2), profile:2 })).expect(out.why == "Denied_Profile")
  run denied_profile_absent_run = init.then(act({ ...clean(2), profile:0 })).expect(out.why == "Denied_Profile")
  run denied_target_run = init.then(act({ ...clean(2), target:2 })).expect(out.why == "Denied_Target")
  run denied_write_run = init.then(act({ ...clean(2), write:false })).expect(out.why == "Denied_Write")
  run denied_operation_run = init.then(act({ ...clean(2), gop:3 })).expect(out.why == "Denied_Operation")
  run denied_unknown_run = init.then(act({ ...clean(2), grant:1 })).expect(out.why == "Denied_Operation")
  run denied_topic_run = init.then(act({ ...clean(2), gtopic:2 })).expect(out.why == "Denied_Topic")
  run denied_version_run = init.then(act({ ...clean(2), hasExp:false })).expect(out.why == "Denied_Version")
  run write_on_read_run = init.then(act({ ...clean(10), write:true })).expect(out.why == "Write_On_Read" and dispatches == 0)
  run stale_run = init.then(act({ ...clean(2), exp:2 })).expect(out.why == "Stale_Store" and dispatches == 0)
  run stale_before_lookup_run = init.then(act({ ...clean(2), exp:2, ra:1, registered:false })).expect(out.why == "Stale_Store")
  run missing_topic_run = init.then(act({ ...clean(2), registered:false })).expect(out.why == "Missing_Topic")
  run register_unregistered_run = init.then(act({ ...clean(0), registered:false })).expect(out.kind == "dispatch")
  run missing_task_run = init.then(act({ ...clean(3), ra:1 })).expect(out.why == "Missing_Task")
  run missing_parent_run = init.then(act({ ...clean(4), rb:1 })).expect(out.why == "Missing_Task")
  run foreign_task_run = init.then(act({ ...clean(7), rb:2 })).expect(out.why == "Scope_Mismatch")
  run missing_comment_run = init.then(act({ ...clean(9), rc:1 })).expect(out.why == "Missing_Comment")
  run foreign_comment_run = init.then(act({ ...clean(9), rc:2 })).expect(out.why == "Scope_Mismatch")
  run already_promoted_run = init.then(act({ ...clean(9), rc:4 })).expect(out.why == "Already_Promoted" and dispatches == 0)
  run wrong_reply_run = init.then(act({ ...clean(8), rr:2 })).expect(out.why == "Scope_Mismatch")
  run missing_reply_run = init.then(act({ ...clean(8), rr:1 })).expect(out.why == "Missing_Comment")
  run two_dispatches_run = init.then(act(clean(2))).then(act(clean(3))).expect(dispatches == 2)
}
