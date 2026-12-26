// One commit ticket and one push ticket with kills, a user at work and another
// pusher (docs/migration/noko-git-steps.md section 13). The model decides with
// its own copy of the tables of section 8; odin/gitstep/replay calls the
// production procedures with the inputs in `last` and compares the results.
//
// Commits: 0 the parent P, 1 and 2 candidates of the ticket, 3 a user commit on
// top of a candidate, 4 a user commit on P.
// remote: 0 the parent, 1 the commit, 2 another commit, 3 missing.
// phase: start, prepare, update, observe, sync, push_read, push_send,
// push_after, end.
//
// One assumption: an update lands only while the branch is still at its expected
// value, the compare-and-set of update-ref. Without it two commits of one
// ticket could reach the branch.
module git_step {
  type State = {
    tip:int, inBranch:Set[int], entries:Set[int], attempt:int, phase:str, switched:bool,
    pending:int, late:int, made:int, failed:bool, committed:int, commitOk:bool, settled:bool,
    pushAttempt:int, remote:int, lateSend:bool, exitOk:bool, sent:int, sendUnknown:bool, forced:bool,
    mayCommit:bool, mayPush:bool, stopped:bool, stoppedAttempt:int, stoppedPush:int, result:str
  }
  // The decision taken by the last action, with its inputs. name is "none" for
  // an action that takes no decision.
  type Decision = {
    name:str, out:str,
    scanOk:bool, elsewhere:bool, entry:bool, contained:bool, atTip:bool, tipIsParent:bool, repeated:bool,
    observed:bool, candidate:bool, ownContained:bool, ownAtTip:bool, updateFailed:bool,
    tip:int, exitOk:bool, commit:bool, push:bool
  }
  var s: State
  var last: Decision

  pure val silent = {name:"none", out:"", scanOk:false, elsewhere:false, entry:false, contained:false,
    atTip:false, tipIsParent:false, repeated:false, observed:false, candidate:false, ownContained:false,
    ownAtTip:false, updateFailed:false, tip:0, exitOk:false, commit:false, push:false}

  pure def beforeCommit(d:Decision): str =
    if (not(d.scanOk)) (if (d.repeated) "Lost" else "Refuse")
    else if (d.elsewhere) "Lost"
    else if (not(d.entry)) "Prepare"
    else if (d.contained and d.atTip) "Sync"
    else if (d.contained) "Done"
    else if (d.tipIsParent) "Prepare"
    else "Lost"

  pure def afterUpdate(d:Decision): str =
    if (not(d.observed)) "Lost"
    else if (d.candidate) "Sync_Candidate"
    else if (d.ownContained) (if (d.ownAtTip) "Sync_Own" else "Done_Own")
    else if (d.updateFailed and d.tipIsParent) "Ref_Update"
    else if (d.updateFailed) "Moved"
    else "Lost"

  // tip: 0 unreadable, 1 missing, 2 parent, 3 commit, 4 other, the order of
  // Remote_Tip.
  pure def beforePush(tip:int, repeated:bool): str =
    if (tip == 3) "Already"
    else if (tip == 2) "Send"
    else if (repeated) "Lost"
    else if (tip == 0) "Unreachable"
    else "Diverged"

  pure def afterPush(tip:int, exitOk:bool): str =
    if (tip == 3) "Pushed"
    else if (tip == 2 and not(exitOk)) "Rejected"
    else "Lost"

  pure def pushAllowed(commit:bool, push:bool): bool = commit and push

  pure def tipOf(remote:int): int = if (remote == 0) 2 else if (remote == 1) 3 else if (remote == 2) 4 else 1

  action emit(t:State, d:Decision): bool = all { s' = t, last' = d }

  action init_with(commit:bool, push:bool, remoteAt:int): bool = {
    val d = {...silent, name:"push_allowed", commit:commit, push:push,
      out:if (pushAllowed(commit, push)) "true" else "false"}
    all {
      s' = {tip:0, inBranch:Set(0), entries:Set(), attempt:1, phase:"start", switched:false,
        pending:0, late:0, made:0, failed:false, committed:0, commitOk:false, settled:false,
        pushAttempt:1, remote:remoteAt, lateSend:false, exitOk:false, sent:0, sendUnknown:false, forced:false,
        mayCommit:commit, mayPush:push, stopped:false, stoppedAttempt:0, stoppedPush:0, result:"none"},
      last' = d
    }
  }
  action init = {
    nondet commit = oneOf(Set(false, true))
    nondet push = oneOf(Set(false, true))
    nondet remoteAt = oneOf(Set(0, 2, 3))
    init_with(commit, push, remoteAt)
  }

  val own = s.entries.filter(e => e.in(s.inBranch))
  // The entry a scan settles on: a contained one, else the newest.
  val chosen = if (own.size() > 0) own.fold(0, (a, e) => if (e > a) e else a)
    else s.entries.fold(0, (a, e) => if (e > a) e else a)

  action scan_with(readable:bool): bool = {
    val d = {...silent, name:"before_commit", scanOk:readable,
      elsewhere:readable and s.switched and s.entries.size() > 0,
      entry:readable and not(s.switched) and s.entries.size() > 0,
      contained:readable and not(s.switched) and own.size() > 0,
      atTip:readable and not(s.switched) and s.tip == chosen,
      tipIsParent:readable and not(s.switched) and s.tip == 0 and own.size() == 0 and s.entries.size() > 0,
      repeated:s.attempt > 1}
    val out = beforeCommit(d)
    val t =
      if (out == "Prepare") {...s, phase:"prepare", settled:true}
      else if (out == "Sync") {...s, phase:"sync", settled:true, committed:chosen}
      else if (out == "Done") {...s, phase:"end", settled:true, committed:chosen, commitOk:true, result:"ok"}
      else if (out == "Refuse") {...s, phase:"end", result:"refused"}
      else {...s, phase:"end", result:"lost"}
    all { s.phase == "start", s.mayCommit, not(s.stopped), emit(t, {...d, out:out}) }
  }
  action scan = {
    nondet readable = oneOf(Set(false, true))
    scan_with(readable)
  }

  // The candidate is built; HEAD is checked once more.
  action prepare = all {
    s.phase == "prepare", s.made < 2,
    if (s.tip != 0 or s.switched) emit({...s, phase:"end", result:"refused"}, silent)
    else emit({...s, phase:"update", made:s.made + 1, pending:s.made + 1}, silent)
  }
  action update_ok = all {
    s.phase == "update", s.tip == 0,
    emit({...s, phase:"observe", tip:s.pending, inBranch:s.inBranch.union(Set(s.pending)),
      entries:s.entries.union(Set(s.pending)), failed:false}, silent)
  }
  action update_fail = all {
    s.phase == "update",
    emit({...s, phase:"observe", failed:true}, silent)
  }
  // git may write the reflog and die before the ref moves.
  action entry_without_ref = all {
    s.phase == "update", s.tip == 0,
    emit({...s, phase:"observe", entries:s.entries.union(Set(s.pending)), failed:true}, silent)
  }
  action observe_with(readable:bool): bool = {
    val d = {...silent, name:"after_update", observed:readable,
      candidate:readable and s.tip == s.pending,
      ownContained:readable and own.size() > 0,
      ownAtTip:readable and s.tip.in(own),
      updateFailed:s.failed,
      tipIsParent:readable and s.tip == 0}
    val out = afterUpdate(d)
    val t =
      if (out == "Sync_Candidate") {...s, phase:"sync", committed:s.pending}
      else if (out == "Sync_Own") {...s, phase:"sync", committed:chosen}
      else if (out == "Done_Own") {...s, phase:"end", committed:chosen, commitOk:true, result:"ok"}
      else if (out == "Ref_Update" or out == "Moved") {...s, phase:"end", result:"refused"}
      else {...s, phase:"end", result:"lost"}
    all { s.phase == "observe", emit(t, {...d, out:out}) }
  }
  action observe = {
    nondet readable = oneOf(Set(false, true))
    observe_with(readable)
  }
  action sync = all {
    s.phase == "sync",
    emit({...s, phase:"end", commitOk:true, result:"ok"}, silent)
  }

  action user_commits = all {
    s.tip != 3, s.tip != 4,
    val made = if (s.tip == 0) 4 else 3
    emit({...s, tip:made, inBranch:s.inBranch.union(Set(made))}, silent)
  }
  action user_switches = all {
    not(s.switched), s.phase != "end",
    emit({...s, switched:true}, silent)
  }

  val commitPhase = s.phase.in(Set("start", "prepare", "update", "observe", "sync"))
  val pushPhase = s.phase.in(Set("push_read", "push_send", "push_after"))

  // A kill at any phase of the running ticket. An update or send that had
  // started may still land later.
  action kill =
    if (commitPhase) all {
      s.attempt < 3, not(s.stopped),
      emit({...s, attempt:s.attempt + 1, phase:"start", settled:false,
        late:if (s.phase == "update") s.pending else s.late}, silent)
    } else all {
      pushPhase, s.pushAttempt < 3, not(s.stopped),
      emit({...s, pushAttempt:s.pushAttempt + 1, phase:"push_read", settled:false,
        lateSend:s.lateSend or s.phase == "push_send"}, silent)
    }
  action late_lands =
    if (s.late != 0) all {
      s.tip == 0,
      emit({...s, tip:s.late, inBranch:s.inBranch.union(Set(s.late)), entries:s.entries.union(Set(s.late)),
        late:0}, silent)
    } else all {
      s.lateSend, s.remote == 0,
      emit({...s, remote:1, lateSend:false}, silent)
    }
  // A step that ended Lost is repeated by a later resume.
  action resume = all {
    s.phase == "end", s.result == "lost", not(s.stopped),
    if (s.commitOk) all {
      s.pushAttempt < 3,
      emit({...s, pushAttempt:s.pushAttempt + 1, phase:"push_read", result:"none", settled:false}, silent)
    } else all {
      s.attempt < 3,
      emit({...s, attempt:s.attempt + 1, phase:"start", result:"none", settled:false}, silent)
    }
  }
  // A cancel seen before the update or the send ends the run; afterwards only
  // the stop is recorded.
  action cancel = all {
    not(s.stopped), s.phase != "end",
    val t = {...s, stopped:true, stoppedAttempt:s.attempt, stoppedPush:s.pushAttempt}
    if (s.phase.in(Set("start", "prepare", "push_read")))
      emit({...t, phase:"end", result:"cancelled"}, silent)
    else emit(t, silent)
  }

  // The push step follows a successful commit step.
  action next_step = all {
    s.phase == "end", s.commitOk, s.result == "ok", s.pushAttempt == 1, s.sent == 0, not(s.stopped),
    emit({...s, phase:"push_read", result:"none", settled:false}, silent)
  }
  action read_remote_with(readable:bool): bool = {
    val tip = if (readable) tipOf(s.remote) else 0
    val d = {...silent, name:"before_push", tip:tip, repeated:s.pushAttempt > 1}
    val out = beforePush(tip, d.repeated)
    val t =
      if (out == "Already") {...s, phase:"end", result:"ok", settled:true}
      else if (out == "Send") {...s, phase:"push_send", settled:true, sendUnknown:false}
      else if (out == "Unreachable" or out == "Diverged") {...s, phase:"end", result:"refused"}
      else {...s, phase:"end", result:"lost"}
    all { s.phase == "push_read", emit(t, {...d, out:out}) }
  }
  action read_remote = {
    nondet readable = oneOf(Set(false, true))
    read_remote_with(readable)
  }
  // Without force: the remote moves only from the parent.
  action send_ok = all {
    s.phase == "push_send", pushAllowed(s.mayCommit, s.mayPush), s.remote == 0,
    emit({...s, phase:"push_after", remote:1, exitOk:true, sent:s.sent + 1,
      forced:s.forced or s.remote != 0}, silent)
  }
  // git's answer is unknown: a timeout or a broken connection.
  action send_lost_with(lands:bool): bool = all {
    s.phase == "push_send", pushAllowed(s.mayCommit, s.mayPush),
    emit({...s, phase:"push_after", remote:if (lands and s.remote == 0) 1 else s.remote, exitOk:true,
      sent:s.sent + 1, sendUnknown:true}, silent)
  }
  action send_lost = {
    nondet lands = oneOf(Set(false, true))
    send_lost_with(lands)
  }
  action send_refused = all {
    s.phase == "push_send", pushAllowed(s.mayCommit, s.mayPush),
    emit({...s, phase:"push_after", exitOk:false, sent:s.sent + 1}, silent)
  }
  action remote_moves = all {
    s.remote != 2,
    emit({...s, remote:2}, silent)
  }
  action read_again_with(readable:bool): bool = {
    val tip = if (readable) tipOf(s.remote) else 0
    val d = {...silent, name:"after_push", tip:tip, exitOk:s.exitOk}
    val out = afterPush(tip, s.exitOk)
    val t =
      if (out == "Pushed") {...s, phase:"end", result:"ok"}
      else if (out == "Rejected") {...s, phase:"end", result:"refused"}
      else {...s, phase:"end", result:"lost"}
    all { s.phase == "push_after", emit(t, {...d, out:out}) }
  }
  action read_again = {
    nondet readable = oneOf(Set(false, true))
    read_again_with(readable)
  }
  action idle = all { s.phase == "end", emit(s, silent) }

  action step = any {
    scan, prepare, update_ok, update_fail, entry_without_ref, observe, sync, user_commits, user_switches,
    kill, late_lands, resume, cancel, next_step, read_remote, send_ok, send_lost, send_refused,
    remote_moves, read_again, idle
  }

  val oneCommitPerTicket = s.inBranch.filter(c => c == 1 or c == 2).size() <= 1
  val successIsContained = s.commitOk implies (s.committed != 0 and s.committed.in(s.inBranch))
  val pushNeedsBoth = s.sent > 0 implies (s.mayCommit and s.mayPush and s.commitOk)
  // A repeated attempt may refuse only after it established the earlier outcome.
  val earlierKnown =
    if (s.commitOk) (s.pushAttempt == 1 or s.settled) else (s.attempt == 1 or s.settled)
  val unknownNeverDefinite = s.result == "refused" implies (earlierKnown and not(s.sendUnknown))
  val noForce = not(s.forced)
  val stopIsFinal = s.stopped implies (s.attempt == s.stoppedAttempt and s.pushAttempt == s.stoppedPush)
  val safe = oneCommitPerTicket and successIsContained and pushNeedsBoth and unknownNeverDefinite and
    noForce and stopIsFinal

  action done = all { s' = s, last' = last }

  run commit_success_run = init_with(true, true, 0).then(scan_with(true)).then(prepare).then(update_ok)
    .then(observe_with(true)).then(sync)
    .then(all { assert(s.result == "ok" and s.committed == 1 and safe), done })
  run kill_before_update_run = init_with(true, true, 0).then(scan_with(true)).then(prepare).then(kill)
    .then(scan_with(true)).then(prepare).then(update_ok).then(observe_with(true)).then(sync)
    .then(all { assert(s.result == "ok" and s.committed == 2 and safe), done })
  run kill_after_update_run = init_with(true, true, 0).then(scan_with(true)).then(prepare).then(update_ok)
    .then(kill).then(scan_with(true))
    .then(all { assert(last.out == "Sync" and safe), done })
    .then(sync)
    .then(all { assert(s.result == "ok" and s.committed == 1 and safe), done })
  run entry_without_ref_run = init_with(true, true, 0).then(scan_with(true)).then(prepare).then(entry_without_ref)
    .then(kill).then(scan_with(true))
    .then(all { assert(last.out == "Prepare" and safe), done })
  run user_commit_after_kill_run = init_with(true, true, 0).then(scan_with(true)).then(prepare).then(update_ok)
    .then(kill).then(user_commits).then(scan_with(true))
    .then(all { assert(last.out == "Done" and s.committed == 1 and safe), done })
  run user_switch_after_kill_run = init_with(true, true, 0).then(scan_with(true)).then(prepare).then(update_ok)
    .then(kill).then(user_switches).then(scan_with(true))
    .then(all { assert(s.result == "lost" and safe), done })
  run late_update_lands_run = init_with(true, true, 0).then(scan_with(true)).then(prepare).then(kill)
    .then(scan_with(true)).then(prepare).then(late_lands).then(update_fail).then(observe_with(true))
    .then(all { assert(last.out == "Sync_Own" and s.committed == 1 and safe), done })
  run cancel_before_update_run = init_with(true, true, 0).then(scan_with(true)).then(cancel)
    .then(all { assert(s.result == "cancelled" and s.tip == 0 and safe), done })
  run push_success_run = init_with(true, true, 0).then(scan_with(true)).then(prepare).then(update_ok)
    .then(observe_with(true)).then(sync).then(next_step).then(read_remote_with(true)).then(send_ok)
    .then(read_again_with(true))
    .then(all { assert(s.result == "ok" and s.remote == 1 and safe), done })
  run push_needs_permission_run = init_with(true, false, 0).then(scan_with(true)).then(prepare).then(update_ok)
    .then(observe_with(true)).then(sync).then(next_step).then(read_remote_with(true))
    .then(all { assert(s.phase == "push_send" and s.sent == 0 and s.remote == 0 and safe), done })
    .then(send_ok.fail())
  run killed_push_landed_run = init_with(true, true, 0).then(scan_with(true)).then(prepare).then(update_ok)
    .then(observe_with(true)).then(sync).then(next_step).then(read_remote_with(true)).then(send_ok).then(kill)
    .then(read_remote_with(true))
    .then(all { assert(last.out == "Already" and s.sent == 1 and safe), done })
  run killed_push_not_landed_run = init_with(true, true, 0).then(scan_with(true)).then(prepare).then(update_ok)
    .then(observe_with(true)).then(sync).then(next_step).then(read_remote_with(true)).then(kill)
    .then(read_remote_with(true))
    .then(all { assert(last.out == "Send" and safe), done })
  run remote_diverged_run = init_with(true, true, 2).then(scan_with(true)).then(prepare).then(update_ok)
    .then(observe_with(true)).then(sync).then(next_step).then(read_remote_with(true))
    .then(all { assert(last.out == "Diverged" and s.result == "refused" and s.sent == 0 and safe), done })
}
