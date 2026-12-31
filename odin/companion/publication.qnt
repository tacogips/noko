// Independently specified from docs/migration/standalone-companions.md.
// The observable filesystem and caller results are separate from the
// installer's progress. The only installer write to the final name is rename.
module publication {
  type Attempt = {
    build: str,
    phase: str,
    outcome: str,
    admission: str,
    scratch: str,
    verified: bool,
    moved: bool,
    synced: bool,
    reopened: bool,
    closed: bool,
    delivered: bool,
  }

  type Rename = {
    before: str,
    scratch: str,
    verified: bool,
    binding: str,
  }

  type Disk = {
    prior: str,
    destination: str,
    owner: int,
    foreignSeen: bool,
    rename: Rename,
  }

  type Event = {
    op: str,
    who: int,
    build: str,
    input: str,
    binding: str,
    observed: str,
  }

  var first: Attempt
  var second: Attempt
  var disk: Disk
  // An interrupted or uncertain install fences new admissions. An independent
  // exact-name inspection with all writers stopped can prove absence.
  var recovery: str
  var event: Event

  pure val unused: Attempt = {
    build: "none", phase: "new", outcome: "none", admission: "none",
    scratch: "absent", verified: false, moved: false, synced: false,
    reopened: false, closed: false, delivered: false,
  }

  pure val noRename: Rename = {
    before: "none", scratch: "absent", verified: false, binding: "none",
  }

  pure def note(op: str, who: int, input: str, observed: str): Event = {
    op: op, who: who, build: "none", input: input, binding: "none", observed: observed,
  }

  action initAs(name: str): bool = all {
    first' = unused,
    second' = unused,
    disk' = {
      prior: "A", destination: name, owner: 0, foreignSeen: name == "foreign",
      rename: noRename,
    },
    recovery' = "clear",
    event' = note("init", 0, name, name),
  }

  action init = {
    nondet name = Set("absent", "foreign").oneOf()
    initAs(name)
  }

  def attempt(who: int): Attempt = if (who == 1) first else second

  pure def running(a: Attempt): bool = a.phase != "new" and a.phase != "done"

  pure def finish(a: Attempt, outcome: str): Attempt =
    { ...a, phase: "done", outcome: outcome }

  action record(who: int, a: Attempt, fs: Disk, fence: str, e: Event): bool = all {
    first' = if (who == 1) a else first,
    second' = if (who == 2) a else second,
    disk' = fs,
    recovery' = fence,
    event' = e,
  }

  action advance(who: int, a: Attempt, e: Event): bool =
    record(who, a, disk, recovery, e)

  def admission: str =
    if (recovery == "clear") "ordinary"
    else if (recovery == "absent" and disk.destination == "absent") "proven_absent"
    else "unresolved"

  // Both numbered slots are fresh attempt identities. They are independent of
  // the selected build, and name distinct scratch trees even for the same build.
  action beginAs(who: int, build: str, source: str): bool = {
    val a = attempt(who)
    val accepted = admission != "unresolved"
    val started = { ...a, build: build, admission: admission }
    val advancedAttempt = if (not(accepted)) a
               else if (source == "authenticated") { ...started, phase: "copy" }
               else finish(started, "refused")
    all {
      a.phase == "new",
      record(who, advancedAttempt, disk, if (accepted) "clear" else recovery, {
        ...note("begin", who, source,
                if (not(accepted)) "recovery_required"
                else if (advancedAttempt.phase == "done") advancedAttempt.outcome else "admitted"),
        build: build,
      }),
    }
  }

  // A copy fault covers file and directory IO, sync, and checked close. A
  // defective tree reaches independent enumeration, where it must be rejected.
  action copyAs(who: int, result: str): bool = {
    val a = attempt(who)
    val copied = result == "complete" or result == "wrong_tree"
    val scratch = if (result == "copy_failed") "partial"
                  else if (result == "occupied") "foreign"
                  else result
    val staged = { ...a, scratch: scratch }
    all {
      a.phase == "copy",
      advance(who, if (copied) { ...staged, phase: "verify" } else finish(staged, "refused"),
              note("copy", who, result, scratch)),
    }
  }

  action verifyAs(who: int, inspection: str, bypass: bool): bool = {
    val a = attempt(who)
    val verified = a.scratch == "complete" and inspection == "match"
    all {
      a.phase == "verify",
      not(bypass) or not(verified),
      advance(who, if (verified or bypass) { ...a, phase: "ready", verified: verified }
                   else finish(a, "refused"),
              note(if (bypass) "bypass_verify" else "verify", who, inspection,
                   if (verified) "match" else "refused")),
    }
  }

  // A foreign entry represents any occupied name, including a dangling link.
  // This environment action can interleave with staging or recovery.
  action occupy = all {
    disk.destination == "absent",
    record(0, unused, { ...disk, destination: "foreign", foreignSeen: true },
           if (recovery == "absent") "required" else recovery,
           note("occupy", 0, "foreign", "foreign")),
  }

  // Binding is the final rebind observation, sampled at the rename boundary.
  // Parent and scratch drift take away cleanup authority over that scratch.
  // An ambiguous syscall can have a visible effect or leave the name absent.
  action renameAs(who: int, binding: str, result: str, control: str): bool = {
    val a = attempt(who)
    val occupied = disk.destination != "absent"
    val canRename = (binding == "current" or control == "ignore_binding")
                    and (not(occupied) or control == "replace")
    val moved = canRename and (result == "renamed" or result == "lost_after")
    val unknown = canRename and (result == "lost_before" or result == "lost_after")
    val nextScratch = if (moved) "absent"
                      else if (binding == "parent") "unconfirmed"
                      else if (binding == "scratch") "foreign"
                      else a.scratch
    val observed = { ...a, scratch: nextScratch, moved: moved }
    val advancedAttempt = if (unknown) finish(observed, "uncertain")
               else if (moved) { ...observed, phase: "sync" }
               else if (binding == "current" and occupied) finish(observed, "conflict")
               else finish(observed, "refused")
    val fs = if (moved) {
      ...disk, destination: a.build, owner: who,
      rename: {
        before: disk.destination, scratch: if (binding == "scratch") "foreign" else a.scratch,
        verified: a.verified, binding: binding,
      },
    } else disk
    all {
      a.phase == "ready",
      control != "replace" or occupied,
      control != "ignore_binding" or binding != "current",
      // Custody failure stops before the call. With current custody, "blocked"
      // at an occupied name is the exclusive syscall's conflict result.
      canRename or result == "blocked",
      not(canRename) or result != "blocked",
      record(who, advancedAttempt, fs, if (unknown) "required" else recovery, {
        ...note(if (control == "normal") "rename" else control, who, result,
                if (advancedAttempt.phase == "sync") "renamed" else advancedAttempt.outcome),
        binding: binding,
      }),
    }
  }

  action syncAs(who: int, ok: bool): bool = {
    val a = attempt(who)
    all {
      a.phase == "sync",
      record(who, if (ok) { ...a, phase: "reopen", synced: true } else finish(a, "uncertain"),
             disk, if (ok) recovery else "required",
             note("sync", who, if (ok) "ok" else "failed", if (ok) "synced" else "uncertain")),
    }
  }

  action reopenAs(who: int, observation: str): bool = {
    val a = attempt(who)
    val matched = observation == "match" and disk.owner == who and disk.destination == a.build
    all {
      a.phase == "reopen",
      record(who, if (matched) { ...a, phase: "close", reopened: true } else finish(a, "uncertain"),
             disk, if (matched) recovery else "required",
             note("reopen", who, observation, if (matched) "match" else "uncertain")),
    }
  }

  action closeAs(who: int, ok: bool): bool = {
    val a = attempt(who)
    all {
      a.phase == "close",
      record(who, if (ok) { ...a, phase: "receipt", closed: true } else finish(a, "uncertain"),
             disk, if (ok) recovery else "required",
             note("close", who, if (ok) "ok" else "failed", if (ok) "closed" else "uncertain")),
    }
  }

  action receiptAs(who: int, output: str): bool = {
    val a = attempt(who)
    val delivered = output == "complete"
    val advancedAttempt = finish({ ...a, delivered: delivered }, if (delivered) "installed" else "uncertain")
    all {
      a.phase == "receipt",
      record(who, advancedAttempt, disk, if (delivered) recovery else "required",
             note("receipt", who, output, advancedAttempt.outcome)),
    }
  }

  // A process crash does not roll back the directory namespace. The synced
  // bit is evidence of the sync barrier, not a prediction of power-loss survival.
  action crash(who: int): bool = {
    val a = attempt(who)
    val outcome = if (a.moved) "uncertain" else "interrupted"
    all {
      running(a),
      record(who, finish(a, outcome), disk, "required", note("crash", who, "process", outcome)),
    }
  }

  // A current name binding cannot restore custody after an ambiguous rename
  // or a creator crash. A definite failure leaves the stopped attempt in
  // custody of scratch it created, subject to the cleanup binding check.
  action cleanupWith(who: int, binding: str, bypass: bool): bool = {
    val a = attempt(who)
    val owned = Set("partial", "complete", "wrong_tree").contains(a.scratch)
    val definiteFailure = a.outcome == "refused" or a.outcome == "conflict"
    val removed = binding == "current" and owned and (definiteFailure or bypass)
    all {
      a.phase == "done", a.scratch != "absent",
      advance(who, if (removed) { ...a, scratch: "absent" } else a, {
        ...note("cleanup", who, a.scratch, if (removed) "removed" else "preserved"),
        binding: binding,
      }),
    }
  }

  action cleanupAs(who: int, binding: str): bool = cleanupWith(who, binding, false)

  // A fresh inspect is observational even for a full match. It cannot
  // retroactively supply an installer sync, checked close or delivered receipt.
  action inspectAs(build: str, observation: str): bool = {
    val result = if (observation != "readable") "unconfirmed"
                 else if (disk.destination == "absent") "absent"
                 else if (disk.destination == build) "match"
                 else "conflict"
    val fence = if (recovery == "clear") "clear"
                else if (result == "absent") "absent"
                else "required"
    all {
      not(running(first)), not(running(second)),
      record(0, unused, disk, fence, {
        ...note("inspect", 0, observation, result), build: build,
      }),
    }
  }

  // Repeating the same attempt identity cannot start new work, even if the
  // first result was lost. The observation is the historical outcome, with no
  // new receipt. A fresh operator invocation has another identity.
  action retransmit(who: int): bool = {
    val a = attempt(who)
    all {
      a.phase != "new",
      advance(who, a, note("retransmit", who, "same_attempt", a.outcome)),
    }
  }

  action step = {
    nondet who = Set(1, 2).oneOf()
    any {
      nondet build = Set("A", "B").oneOf()
      nondet source = Set("authenticated", "rejected").oneOf()
      beginAs(who, build, source),
      nondet copy = Set("complete", "wrong_tree", "copy_failed", "occupied").oneOf()
      copyAs(who, copy),
      nondet staged = Set("match", "unconfirmed").oneOf()
      verifyAs(who, staged, false),
      occupy,
      nondet binding = Set("current", "parent", "source", "scratch").oneOf()
      nondet rename = Set("blocked", "renamed", "failed", "lost_before", "lost_after").oneOf()
      renameAs(who, binding, rename, "normal"),
      nondet synced = Bool.oneOf()
      syncAs(who, synced),
      nondet reopened = Set("match", "identity_mismatch", "bad_tree", "parent_drift", "unconfirmed").oneOf()
      reopenAs(who, reopened),
      nondet closed = Bool.oneOf()
      closeAs(who, closed),
      nondet output = Set("complete", "partial", "lost").oneOf()
      receiptAs(who, output),
      crash(who),
      nondet cleanup = Set("current", "unconfirmed").oneOf()
      cleanupAs(who, cleanup),
      nondet pin = Set("A", "B").oneOf()
      nondet inspected = Set("readable", "unconfirmed").oneOf()
      inspectAs(pin, inspected),
      retransmit(who),
    }
  }

  // Independent obligations based on namespace and IO observations.
  val exclusive = and {
    not(first.moved and second.moved),
    disk.rename.before == "none" or disk.rename.before == "absent",
  }

  val completeAtPublish = and {
    disk.owner != 0 implies and {
      disk.rename.scratch == "complete",
      disk.rename.verified,
      disk.rename.binding == "current",
    },
  }

  val preservePrior = and {
    disk.prior == "A",
    disk.foreignSeen implies disk.destination == "foreign",
    first.moved implies disk.owner == 1 and disk.destination == first.build,
    second.moved implies disk.owner == 2 and disk.destination == second.build,
    disk.owner == 1 implies first.moved,
    disk.owner == 2 implies second.moved,
  }

  pure def durableSuccess(a: Attempt): bool =
    a.outcome == "installed" implies and {
      a.moved, a.synced, a.reopened, a.closed, a.delivered,
    }

  val successRequiresDurability = durableSuccess(first) and durableSuccess(second)

  pure def orderedOutcome(a: Attempt): bool = and {
    a.synced implies a.moved,
    a.reopened implies a.synced,
    a.closed implies a.reopened,
    a.delivered implies a.closed and a.outcome == "installed",
    a.moved implies a.outcome != "refused" and a.outcome != "interrupted" and a.outcome != "conflict",
    a.outcome == "uncertain" implies not(a.delivered),
  }

  val outcomes = orderedOutcome(first) and orderedOutcome(second)

  val recoveryRequiresAbsence = and {
    first.admission != "unresolved",
    second.admission != "unresolved",
    recovery == "absent" implies and {
      disk.destination == "absent", not(running(first)), not(running(second)),
    },
  }

  val cleanupPreservesUnowned = and {
    (event.op == "cleanup" and event.observed == "removed") implies and {
      event.binding == "current",
      Set("partial", "complete", "wrong_tree").contains(event.input),
      attempt(event.who).phase == "done",
      Set("refused", "conflict").contains(attempt(event.who).outcome),
      not(attempt(event.who).moved),
      attempt(event.who).scratch == "absent",
    },
    (event.op == "cleanup" and event.observed == "preserved") implies
      attempt(event.who).scratch == event.input,
  }

  val safe = and {
    exclusive, completeAtPublish, preservePrior, successRequiresDurability,
    outcomes, recoveryRequiresAbsence, cleanupPreservesUnowned,
  }

  // Counterexample relations each add one fault to the ordinary action space.
  action stepReplace = any {
    step,
    nondet who = Set(1, 2).oneOf()
    renameAs(who, "current", "renamed", "replace"),
  }

  action earlySuccess(who: int): bool = {
    val a = attempt(who)
    all {
      a.phase == "sync",
      advance(who, finish(a, "installed"), note("early_success", who, "premature", "installed")),
    }
  }

  action stepEarlySuccess = any {
    step,
    nondet who = Set(1, 2).oneOf()
    earlySuccess(who),
  }

  action stepSkipVerification = any {
    step,
    nondet who = Set(1, 2).oneOf()
    verifyAs(who, "match", true),
  }

  action stepIgnoreBinding = any {
    step,
    nondet who = Set(1, 2).oneOf()
    renameAs(who, "scratch", "renamed", "ignore_binding"),
  }

  action stepCleanupAfterUncertainRename = any {
    step,
    nondet who = Set(1, 2).oneOf()
    all {
      attempt(who).outcome == "uncertain",
      cleanupWith(who, "current", true),
    },
  }

  action stepCleanupAfterCreatorCrash = any {
    step,
    nondet who = Set(1, 2).oneOf()
    all {
      attempt(who).outcome == "interrupted",
      cleanupWith(who, "current", true),
    },
  }

  action ready(who: int, build: str): bool =
    beginAs(who, build, "authenticated")
      .then(copyAs(who, "complete"))
      .then(verifyAs(who, "match", false))

  action publish(who: int): bool = renameAs(who, "current", "renamed", "normal")

  action deliver(who: int): bool =
    syncAs(who, true)
      .then(reopenAs(who, "match"))
      .then(closeAs(who, true))
      .then(receiptAs(who, "complete"))

  run install_b_run = initAs("absent")
    .then(ready(2, "B"))
    .then(publish(2)).expect(safe and disk.destination == "B" and not(second.delivered))
    .then(deliver(2)).expect(safe and disk.prior == "A" and second.outcome == "installed")
    .then(retransmit(2)).expect(safe and event.observed == "installed" and disk.owner == 2)
    .then(inspectAs("A", "readable")).expect(safe and event.observed == "conflict")
    .then(inspectAs("B", "readable")).expect(safe and event.observed == "match")

  run concurrent_conflict_run = initAs("absent")
    .then(ready(1, "A"))
    .then(ready(2, "B"))
    .then(publish(1))
    .then(renameAs(2, "current", "blocked", "normal"))
      .expect(safe and second.outcome == "conflict" and disk.owner == 1)
    .then(cleanupAs(2, "current")).expect(safe and second.scratch == "absent" and disk.owner == 1)
    .then(deliver(1)).expect(safe and first.outcome == "installed" and disk.destination == "A")

  run foreign_conflict_run = initAs("foreign")
    .then(ready(2, "B"))
    .then(renameAs(2, "current", "blocked", "normal"))
      .expect(safe and second.outcome == "conflict" and disk.destination == "foreign")

  run crash_before_rename_run = initAs("absent")
    .then(ready(1, "A"))
    .then(crash(1)).expect(safe and first.outcome == "interrupted" and disk.destination == "absent")
    .then(retransmit(1)).expect(safe and event.observed == "interrupted" and not(first.moved))
    .then(beginAs(2, "A", "authenticated"))
      .expect(safe and event.observed == "recovery_required" and second.phase == "new")
    .then(cleanupAs(1, "unconfirmed")).expect(safe and first.scratch == "complete")
    .then(cleanupAs(1, "current"))
      .expect(safe and event.observed == "preserved" and first.scratch == "complete" and recovery == "required")
    .then(inspectAs("A", "readable")).expect(safe and event.observed == "absent" and recovery == "absent")
    .then(cleanupAs(1, "current"))
      .expect(safe and event.observed == "preserved" and first.scratch == "complete" and recovery == "absent")

  run fresh_retry_run = initAs("absent")
    .then(ready(1, "A"))
    .then(renameAs(1, "current", "lost_before", "normal"))
      .expect(safe and first.outcome == "uncertain" and not(first.moved))
    .then(cleanupAs(1, "current"))
      .expect(safe and event.observed == "preserved" and first.scratch == "complete" and recovery == "required")
    .then(retransmit(1)).expect(safe and event.observed == "uncertain" and disk.destination == "absent")
    .then(inspectAs("A", "unconfirmed")).expect(safe and recovery == "required")
    .then(inspectAs("A", "readable")).expect(safe and recovery == "absent")
    .then(ready(2, "A")).expect(safe and second.admission == "proven_absent")
    .then(publish(2))
    .then(deliver(2)).expect(safe and second.outcome == "installed" and disk.owner == 2 and not(first.moved))
    .then(cleanupAs(1, "current"))
      .expect(safe and event.observed == "preserved" and first.scratch == "complete" and disk.owner == 2)

  run recovery_absence_race_run = initAs("absent")
    .then(ready(1, "A"))
    .then(crash(1))
    .then(inspectAs("A", "readable")).expect(safe and recovery == "absent")
    .then(occupy)
    .then(beginAs(2, "A", "authenticated"))
      .expect(safe and second.phase == "new" and disk.destination == "foreign")

  run crash_after_rename_run = initAs("absent")
    .then(ready(2, "B"))
    .then(publish(2))
    .then(crash(2)).expect(safe and second.outcome == "uncertain" and not(second.synced))
    .then(inspectAs("B", "readable"))
      .expect(safe and event.observed == "match" and recovery == "required" and disk.owner == 2)
    .then(beginAs(1, "B", "authenticated")).expect(safe and first.phase == "new" and not(second.delivered))

  run lost_rename_reply_run = initAs("absent")
    .then(ready(1, "A"))
    .then(renameAs(1, "current", "lost_after", "normal"))
      .expect(safe and first.outcome == "uncertain" and first.moved and not(first.synced))
    .then(retransmit(1)).expect(safe and event.observed == "uncertain" and disk.owner == 1)

  run uncertain_reopen_run = initAs("absent")
    .then(ready(1, "B"))
    .then(publish(1))
    .then(syncAs(1, true))
    .then(reopenAs(1, "identity_mismatch"))
      .expect(safe and first.synced and not(first.reopened) and first.outcome == "uncertain")
    .then(inspectAs("B", "readable"))
      .expect(safe and event.observed == "match" and not(first.delivered) and disk.destination == "B")

  run receipt_loss_run = initAs("absent")
    .then(ready(1, "B"))
    .then(publish(1))
    .then(syncAs(1, true))
    .then(reopenAs(1, "match"))
    .then(closeAs(1, true))
    .then(receiptAs(1, "lost"))
      .expect(safe and first.closed and not(first.delivered) and first.outcome == "uncertain")
    .then(retransmit(1))
      .expect(safe and event.observed == "uncertain" and disk.owner == 1 and first.phase == "done")

  run sync_failure_run = initAs("absent")
    .then(ready(1, "A"))
    .then(publish(1))
    .then(syncAs(1, false))
      .expect(safe and first.outcome == "uncertain" and not(first.synced) and disk.owner == 1)

  run close_failure_run = initAs("absent")
    .then(ready(2, "B"))
    .then(publish(2))
    .then(syncAs(2, true))
    .then(reopenAs(2, "match"))
    .then(closeAs(2, false))
      .expect(safe and second.outcome == "uncertain" and not(second.closed) and disk.owner == 2)

  run parent_and_source_drift_run = initAs("absent")
    .then(ready(1, "A"))
    .then(ready(2, "B"))
    .then(renameAs(1, "parent", "blocked", "normal"))
    .then(renameAs(2, "source", "blocked", "normal"))
      .expect(safe and first.outcome == "refused" and second.outcome == "refused" and disk.destination == "absent")
    .then(cleanupAs(1, "current")).expect(safe and first.scratch == "unconfirmed")
    .then(cleanupAs(2, "current")).expect(safe and second.scratch == "absent")

  run scratch_drift_run = initAs("absent")
    .then(ready(2, "B"))
    .then(renameAs(2, "scratch", "blocked", "normal"))
      .expect(safe and second.outcome == "refused" and not(second.moved))
    .then(cleanupAs(2, "current")).expect(safe and second.scratch == "foreign" and disk.destination == "absent")

  run verification_refusal_run = initAs("absent")
    .then(beginAs(1, "A", "rejected")).expect(safe and first.scratch == "absent" and first.outcome == "refused")
    .then(beginAs(2, "B", "authenticated"))
    .then(copyAs(2, "wrong_tree"))
    .then(verifyAs(2, "match", false))
      .expect(safe and second.outcome == "refused" and not(second.verified) and disk.destination == "absent")

  run definite_failure_cleanup_run = initAs("absent")
    .then(beginAs(1, "A", "authenticated"))
    .then(copyAs(1, "copy_failed"))
      .expect(safe and first.outcome == "refused" and first.scratch == "partial")
    .then(cleanupAs(1, "unconfirmed"))
      .expect(safe and event.observed == "preserved" and first.scratch == "partial")
    .then(beginAs(2, "B", "authenticated"))
    .then(copyAs(2, "copy_failed"))
      .expect(safe and second.outcome == "refused" and second.scratch == "partial")
    .then(cleanupAs(2, "current"))
      .expect(safe and event.observed == "removed" and second.scratch == "absent"
        and first.scratch == "partial" and disk.destination == "absent")
}
