// One serialized Open; tokens survive process death and selection changes.
module owner {
  type Stamp = { owner: int, epoch: int, lock: int, generation: int, profile: int, challenge: int }
  type Request = { stamp: Stamp, nonce: int, chain: bool, materialized: bool, live: bool }
  type Event = { op: str, arg: int, input: Request, result: str, echoed: Request, called: bool }

  pure val MAX = 18446744073709551615
  pure val empty: Stamp = { owner: 0, epoch: 0, lock: 0, generation: 0, profile: 0, challenge: 0 }
  pure val absent: Request = { stamp: empty, nonce: 0, chain: false, materialized: false, live: false }
  pure def event(op: str, arg: int, input: Request, result: str, echoed: Request): Event =
    { op: op, arg: arg, input: input, result: result, echoed: echoed, called: false }

  type OwnerState = { stamp: Stamp, ready: Stamp, frozen: Request, wire: Request, claimed: Request, pending: Request,
           accepted: Request, reply: Request, hostAttached: bool, submittedAt: int, expired: bool, accepting: bool,
           physical: bool, readyBytes: Stamp, ack: Request, fault: bool, retired: bool,
           processBytes: Request, decoded: bool }
  var s: OwnerState
  var last: Event

  pure def initial(physical: bool): OwnerState =
    { stamp: empty.with("lock", 1), ready: empty, frozen: absent, wire: absent,
      claimed: absent, pending: absent, accepted: absent, reply: absent, hostAttached: false,
      submittedAt: 0, expired: false, accepting: true, physical: physical,
      readyBytes: empty, ack: absent, fault: false, retired: false, processBytes: absent, decoded: false }
  action init = all { s' = initial(false), last' = event("init", 0, absent, "None", absent) }
  action physicalInit = all { s' = initial(true), last' = event("init", 0, absent, "None", absent) }

  action acquire(who: int): bool = {
    val free = s.stamp.owner == 0 and s.stamp.epoch < 2
    val result = if (free) "Elected" else if (s.stamp.owner == 0 and s.physical) "HistoryLimit" else "Held"
    val nextStamp = { owner: who, epoch: s.stamp.epoch + 1, lock: s.stamp.lock,
                 generation: 1, profile: if (s.physical and s.stamp.profile != 0) s.stamp.profile else 1, challenge: 1 }
    all {
      s' = if (free) s.with("stamp", nextStamp).with("accepting", true).with("reply", absent)
        .with("fault", false).with("retired", false) else s,
      last' = event("lock", who, absent, result, absent),
    }
  }

  // Probe an independent lock description and close it without starting
  // a third modeled incarnation.
  action probeLock(who: int): bool = all {
    s.physical,
    s' = s,
    last' = event("probeLock", who, absent, if (s.stamp.owner == 0) "Acquired" else "Contended", absent),
  }

  action hostAttach(attached: bool): bool = all {
    s.stamp.owner != 0, s.hostAttached != attached, not(attached) or s.accepting,
    s' = if (attached) s.with("hostAttached", true)
         else s.with("hostAttached", false).with("pending", absent).with("accepted", absent),
    last' = event("hostAttach", if (attached) 1 else 0, absent, if (attached) "HostAttached" else "Detached", absent),
  }

  action publish(who: int, written: bool): bool = {
    val ok = who == s.stamp.owner and s.hostAttached and s.accepting and s.stamp.generation != 0
      and (written or (s.physical and s.readyBytes == s.stamp))
    val writeFailed = s.physical and who == s.stamp.owner and s.hostAttached and s.accepting
      and s.stamp.generation != 0 and s.readyBytes != s.stamp and not(written)
    val bytesAfter = if (ok) s.stamp else if (who != s.stamp.owner or writeFailed or not(s.accepting)) s.readyBytes else empty
    all {
      not(s.physical) or (s.accepted == absent and s.claimed == absent and s.processBytes == absent),
      not(writeFailed) or (s.pending == absent and s.ack == absent),
      s' = s.with("readyBytes", if (s.physical) bytesAfter else empty)
        .with("fault", s.fault or writeFailed).with("accepting", s.accepting and not(writeFailed))
        .with("ready", if (who != s.stamp.owner) s.ready else if (ok) s.stamp else empty),
      last' = event("ready", if (written) who else -who, absent, if (ok) "Ready" else "Refused", absent),
    }
  }

  action freeze: bool = all {
    s.ready != empty, s.frozen == absent,
    s' = s.with("frozen", { stamp: s.ready, nonce: 1, chain: true, materialized: true, live: true }),
    last' = event("freeze", 0, absent, "Frozen", absent),
  }

  action submit(fault: int): bool = {
    val req = if (fault == 1) s.frozen.with("chain", false)
      else if (fault == 2) s.frozen.with("materialized", false)
      else if (fault == 3) s.frozen.with("live", false) else s.frozen
    all {
      s.frozen != absent, s.wire == absent, s.claimed == absent, s.pending == absent, s.processBytes == absent,
      s' = s.with("wire", req).with("submittedAt", s.stamp.epoch),
      last' = event("submit", fault, req, "Submitted", absent),
    }
  }

  pure def bound(r: Request, stamp: Stamp, expired: bool): bool =
    r.nonce != 0 and r.chain and r.materialized and r.live and not(expired)
      and r.stamp.owner == stamp.owner and r.stamp.epoch == stamp.epoch
      and r.stamp.lock == stamp.lock and r.stamp.profile == stamp.profile
      and r.stamp.generation == stamp.generation and stamp.generation != 0

  action consume: bool = {
    val ok = s.accepting and s.ready == s.stamp and bound(s.wire, s.stamp, s.expired)
      and s.wire.stamp.challenge == s.stamp.challenge and s.stamp.challenge == 1
    all {
      s.stamp.owner != 0, s.hostAttached, s.wire != absent, s.claimed == absent,
      not(s.physical),
      s' = s.with("wire", absent).with("claimed", if (ok) s.wire else absent),
      last' = event("consume", s.submittedAt, s.wire, if (ok) "Claimed" else "Refused", absent),
    }
  }

  // Atomic poll stages retain the submitted image before rename and the
  // PROCESS image through reread and retirement. Stop cannot start a claim.
  action renameOpen: bool = all {
    s.physical, s.accepting, s.ready == s.stamp, s.hostAttached, s.wire != absent,
    s.processBytes == absent, s.claimed == absent, s.ack == absent, s.accepted == absent,
    s' = s.with("processBytes", s.wire).with("wire", absent).with("decoded", false),
    last' = event("renameOpen", s.submittedAt, s.wire, "Renamed", absent),
  }

  action readProcess: bool = all {
    s.physical, s.processBytes != absent, not(s.decoded),
    s' = s.with("decoded", true),
    last' = event("readProcess", s.submittedAt, s.processBytes, "Read", absent),
  }

  action retireProcess: bool = {
    val req = s.processBytes
    val ok = s.ready == s.stamp and bound(req, s.stamp, s.expired)
      and req.stamp.challenge == s.stamp.challenge and s.stamp.challenge == 1
    all {
      s.physical, s.processBytes != absent, s.decoded,
      s' = s.with("processBytes", absent).with("decoded", false).with("claimed", if (ok) req else absent),
      last' = event("consume", s.submittedAt, req, if (ok) "Claimed" else "Refused", absent),
    }
  }

  action physicalClaim = renameOpen.then(readProcess).then(retireProcess)

  action rotate(written: bool): bool = {
    val rotated = written and s.accepting and s.ready == s.stamp
    val queued = rotated and s.hostAttached and bound(s.claimed, s.stamp, s.expired)
    val rotationFault = s.physical and not(written) and s.accepting and s.ready == s.stamp
    val nextStamp = s.stamp.with("challenge", 2)
    all {
      s.claimed != absent,
      s' = if (rotated) s.with("stamp", nextStamp).with("ready", nextStamp).with("claimed", absent)
          .with("pending", if (queued) s.claimed else absent)
          .with("readyBytes", if (s.physical) nextStamp else empty)
        else s.with("claimed", absent).with("ready", empty).with("accepting", false)
          .with("fault", s.fault or rotationFault),
      last' = event("rotate", if (written) 1 else 0, s.claimed, if (queued) "Pending" else "Refused", absent),
    }
  }

  action deliver(callbackAccepted: bool): bool = {
    val take = s.accepting and s.hostAttached and bound(s.pending, s.stamp, false)
    val called = take and not(s.expired)
    val ok = called and callbackAccepted
    all {
      s.frozen != absent,
      s' = if (take) s.with("pending", absent).with("accepted", if (ok) s.pending else s.accepted) else s,
      last' = event("deliver", if (callbackAccepted) 1 else 0, s.pending,
        if (ok) "Delivered" else "Refused", absent).with("called", called),
    }
  }

  // The state-lock transfer precedes READY validation and reply I/O.
  action takeAck: bool = all {
    s.physical, s.accepting, s.hostAttached, s.accepted != absent, s.ack == absent,
    s.claimed == absent, s.processBytes == absent,
    s' = s.with("ack", s.accepted).with("accepted", absent),
    last' = event("takeAck", 0, s.accepted, "InFlight", absent),
  }

  action publishAck(written: bool): bool = {
    val liveAck = s.accepting and s.ready == s.stamp and bound(s.ack, s.stamp, s.expired)
    val ok = liveAck and written
    val failed = liveAck and not(written)
    all {
      s.physical, s.ack != absent,
      s' = s.with("ack", absent).with("reply", if (ok) s.ack else s.reply)
        .with("fault", s.fault or failed).with("accepting", s.accepting and not(failed))
        .with("ready", if (failed) empty else s.ready)
        .with("pending", if (failed) absent else s.pending)
        .with("accepted", if (failed) absent else s.accepted),
      last' = event("publishAck", if (written) 1 else 0, s.ack,
        if (ok) "Replied" else if (failed) "Fault" else "Refused", if (ok) s.ack else absent),
    }
  }

  action reply: bool = {
    val ok = s.accepting and s.hostAttached and s.ready == s.stamp and bound(s.accepted, s.stamp, s.expired)
    all {
      not(s.physical), s.accepted != absent, s.reply == absent,
      s' = s.with("accepted", absent).with("reply", if (ok) s.accepted else absent),
      last' = event("reply", 0, s.accepted, if (ok) "Replied" else "Refused", if (ok) s.accepted else absent),
    }
  }

  action read(nonce: int): bool = {
    val ok = s.accepting and s.ready == s.stamp and bound(s.reply, s.ready, s.expired)
      and s.reply == s.frozen and s.reply.nonce == nonce
    all {
      s.reply != absent,
      s' = if (s.physical) s else s.with("reply", absent),
      last' = event("read", nonce, s.reply, if (ok) "Attached"
        else if (s.physical and nonce != s.reply.nonce and s.ready == s.stamp and not(s.expired)) "Waiting"
        else "Refused", absent),
    }
  }

  action changeSelection(profile: int): bool = {
    val changed = s.stamp.profile != profile
    val gen = if (not(changed)) s.stamp.generation
      else if (s.stamp.generation == MAX) 0 else s.stamp.generation + 1
    val nextStamp = s.stamp.with("profile", profile).with("generation", gen)
    all {
      s.stamp.owner != 0, s.accepting, s.stamp.generation != 0, s.ack == absent,
      not(s.physical) or (s.processBytes == absent and s.claimed == absent),
      // A/B/A remains distinguishable. Further switches in this finite history
      // use the explicit exhaustion boundary, never a recycled generation.
      not(changed) or s.stamp.generation < 3 or s.stamp.generation == MAX,
      s' = if (changed) s.with("stamp", nextStamp).with("ready", empty)
             .with("claimed", absent).with("pending", absent).with("accepted", absent) else s,
      last' = event("select", profile, absent, if (gen == 0) "Invalidated" else "Selected", absent),
    }
  }

  action maxGeneration: bool = all {
    s.stamp.owner != 0, s.stamp.generation == 1, s.frozen == absent,
    not(s.physical) or s.accepting,
    s' = s.with("stamp", s.stamp.with("generation", MAX)).with("ready", empty),
    last' = event("generationBoundary", 0, absent, "Max", absent),
  }

  action stoppedGenerationProbe: bool = all {
    s.physical, s.stamp.owner != 0, not(s.accepting),
    s' = s,
    last' = event("generationBoundary", 0, absent, "Refused", absent),
  }

  action cut(kind: str): bool = all {
    s.stamp.owner != 0,
    not(s.physical) or kind == "expire" or s.processBytes == absent,
    kind != "replaceLock" or s.stamp.lock == 1,
    s' = if (kind == "expire") s.with("expired", true)
      else if (kind == "stop") s.with("accepting", false).with("ready", empty).with("pending", absent).with("accepted", absent)
      else s.with("accepting", false).with("hostAttached", false).with("ready", empty)
        .with("claimed", absent).with("pending", absent).with("accepted", absent).with("ack", absent)
        .with("stamp", s.stamp.with("owner", 0).with("lock", if (kind == "replaceLock") 2 else s.stamp.lock)),
    last' = event(kind, 0, absent, "Cut", absent),
  }

  action shutdown(retirementSucceeded: bool): bool = all {
    s.physical, s.stamp.owner != 0, not(s.accepting), not(s.retired),
    s' = s.with("ready", empty).with("readyBytes", if (retirementSucceeded) empty else s.readyBytes)
      .with("claimed", absent).with("pending", absent).with("accepted", absent).with("ack", absent)
      .with("retired", retirementSucceeded).with("fault", s.fault or not(retirementSucceeded)),
    last' = event("shutdown", if (retirementSucceeded) 1 else 0, absent,
      if (retirementSucceeded) "Retired" else "Fault", absent),
  }

  action step = any {
    acquire(1), acquire(2), probeLock(1), probeLock(2), hostAttach(true), hostAttach(false),
    publish(1, true), publish(2, true), publish(1, false), publish(2, false),
    freeze, submit(0), submit(1), submit(2), submit(3), consume, rotate(true), rotate(false),
    deliver(true), deliver(false), reply, read(1), read(2), changeSelection(1), changeSelection(2), maxGeneration,
    stoppedGenerationProbe,
    cut("expire"), cut("stop"), cut("crash"), cut("replaceLock"),
    takeAck, publishAck(true), publishAck(false), shutdown(true), shutdown(false),
    renameOpen, readProcess, retireProcess,
  }

  val safe = and {
    s.physical and s.ready != empty implies s.readyBytes == s.ready,
    s.decoded implies (s.physical and s.processBytes != absent),
    s.processBytes != absent implies (s.physical and s.wire == absent and s.claimed == absent),
    s.ack != absent implies (s.physical and bound(s.ack, s.stamp, false)),
    s.retired implies (s.ready == empty and not(s.accepting)),
    (last.op == "read" and s.physical) implies s.reply == last.input,
    s.ready == empty or (s.ready == s.stamp and s.stamp.owner != 0 and s.accepting and s.stamp.generation != 0),
    s.claimed == absent or (bound(s.claimed, s.stamp, false) and s.claimed.stamp.challenge == s.stamp.challenge),
    s.pending == absent or (s.hostAttached and s.accepting and bound(s.pending, s.stamp, false)
      and s.pending.stamp.challenge == 1 and s.stamp.challenge == 2),
    s.accepted == absent or (s.hostAttached and s.accepting and bound(s.accepted, s.stamp, false)),
    last.result == "Replied" implies (s.accepted == absent and s.reply == last.input and last.echoed == last.input),
    last.result == "Attached" implies (last.input == s.frozen and last.input.nonce == last.arg
      and s.ready == s.stamp and bound(last.input, s.ready, s.expired)),
    last.called implies (last.op == "deliver" and s.hostAttached and s.accepting
      and s.pending == absent and bound(last.input, s.stamp, s.expired)),
    last.result == "Delivered" implies (last.called and last.arg == 1 and s.accepted == last.input),
    s.stamp.generation == 0 implies (s.ready == empty and s.pending == absent and s.accepted == absent),
  }

  val noAttach = last.result != "Attached"
  val noFence = not(last.op == "consume" and last.result == "Refused" and last.arg == 1
    and last.input.stamp.epoch == 1 and s.stamp.epoch == 2 and last.input.stamp.lock == s.stamp.lock)
  val noABA = not(last.op == "consume" and last.result == "Refused" and last.input.stamp.generation == 1
                  and s.stamp.generation == 3 and last.input.stamp.profile == s.stamp.profile
                  and last.input.stamp.epoch == s.stamp.epoch and last.input.chain and last.input.materialized
                  and last.input.live and not(s.expired) and s.accepting and s.ready == s.stamp)

  action opened = init.then(acquire(1)).expect(last.result == "Elected")
    .then(hostAttach(true)).then(publish(1, true)).then(freeze)
  action requested = opened.then(submit(0))
  action waiting = requested.then(consume).then(rotate(true))
  action delivered = waiting.then(deliver(true))
    .expect(last.result == "Delivered" and last.called and s.accepted == s.frozen and s.pending == absent and s.reply == absent)
  action replied = delivered.then(reply)
    .expect(last.result == "Replied" and s.accepted == absent and s.reply == s.frozen)

  run attach_run = replied.then(read(1)).expect(safe and not(noAttach))
    .then(deliver(true)).expect(last.result == "Refused" and s.pending == absent and s.accepted == absent)
    .then(cut("stop")).then(deliver(true)).expect(safe and last.result == "Refused")
  run fence_run = requested.then(cut("crash")).then(acquire(2)).then(hostAttach(true)).then(publish(2, true))
    .then(consume).expect(safe and not(noFence) and s.stamp.lock == 1)
  run pre_submit_takeover_run = opened.then(cut("crash")).then(acquire(2)).then(hostAttach(true)).then(publish(2, true))
    .then(submit(0)).then(consume).expect(safe and last.result == "Refused" and last.arg == 2)
  run aba_run = requested.then(changeSelection(2)).then(changeSelection(1)).then(publish(1, true))
    .then(consume).expect(safe and not(noABA))
  run replay_challenge_run = delivered.then(submit(0)).then(consume)
    .expect(safe and last.result == "Refused" and s.stamp.challenge == 2 and s.accepted != absent)
  run failed_rotation_run = requested.then(consume).then(rotate(false))
    .expect(safe and last.result == "Refused" and s.pending == absent and s.ready == empty)
  run expired_rotation_run = requested.then(consume).then(cut("expire")).then(rotate(true))
    .expect(safe and last.result == "Refused" and s.pending == absent and s.ready.challenge == 2)
  run replaced_lock_run = requested.then(cut("replaceLock")).then(acquire(2)).then(hostAttach(true)).then(publish(2, true))
    .then(consume).expect(safe and last.result == "Refused" and s.stamp.lock == 2)
  run publication_run = init.then(acquire(1)).then(acquire(2)).expect(last.result == "Held")
    .then(hostAttach(true)).then(publish(2, true)).then(publish(1, false)).expect(safe and s.ready == empty)
  run expired_submit_run = requested.then(cut("expire")).then(consume).expect(safe and last.result == "Refused")
  run expired_pending_run = waiting.then(cut("expire")).then(deliver(true))
    .expect(safe and last.result == "Refused" and not(last.called) and s.pending == absent)
  run expired_accept_run = delivered.then(cut("expire")).then(reply)
    .expect(safe and last.result == "Refused" and s.accepted == absent and s.reply == absent)
  run expired_reply_run = replied.then(cut("expire")).then(read(1)).expect(safe and last.result == "Refused")
  run expired_delivery_run = waiting.then(cut("expire")).then(deliver(true))
    .expect(safe and last.result == "Refused" and not(last.called) and s.accepted == absent and s.reply == absent)
  run wrong_nonce_run = replied.then(read(2)).expect(safe and last.result == "Refused")
  run bad_chain_run = opened.then(submit(1)).then(consume).expect(safe and last.result == "Refused")
  run bad_profile_run = opened.then(submit(2)).then(consume).expect(safe and last.result == "Refused")
  run generation_max_run = init.then(acquire(1)).then(hostAttach(true)).then(maxGeneration).then(publish(1, true)).then(freeze)
    .then(submit(0)).then(consume).then(rotate(true)).then(deliver(true))
    .then(changeSelection(1)).expect(safe and s.stamp.generation == MAX and s.accepted != absent)
    .then(changeSelection(2)).expect(safe and s.stamp.generation == 0 and s.accepted == absent)
  run unattached_ready_run = init.then(acquire(1)).then(publish(1, true))
    .expect(safe and last.result == "Refused" and s.ready == empty)
    .then(hostAttach(true)).then(publish(1, true)).expect(safe and last.result == "Ready")
  run detached_rotation_run = requested.then(consume).then(hostAttach(false)).then(rotate(true))
    .expect(safe and last.result == "Refused" and s.ready.challenge == 2 and s.pending == absent)
    .then(deliver(true)).expect(safe and last.result == "Refused" and s.accepted == absent)
  run detached_accept_run = delivered.then(hostAttach(false)).then(deliver(true))
    .expect(safe and last.result == "Refused" and s.pending == absent and s.accepted == absent and s.reply == absent)
  run stopped_pending_run = waiting.then(cut("stop")).then(deliver(true))
    .expect(safe and last.result == "Refused" and not(last.called)
      and s.pending == absent and s.accepted == absent and s.reply == absent)
  run rejected_callback_run = waiting.then(deliver(false))
    .expect(safe and last.result == "Refused" and last.called and s.pending == absent and s.accepted == absent)
    .then(deliver(true)).expect(safe and last.result == "Refused" and not(last.called) and s.reply == absent)
  action physicalOpened = physicalInit.then(acquire(1)).then(hostAttach(true)).then(publish(1, true)).then(freeze)
  action physicalRequested = physicalOpened.then(submit(0))
  action physicalDelivered = physicalRequested.then(physicalClaim).then(rotate(true)).then(deliver(true))
  run physical_aba_run = physicalRequested.then(changeSelection(2)).then(changeSelection(1))
    .expect(safe and s.ready == empty and s.readyBytes == s.frozen.stamp and s.wire == s.frozen)
    .then(publish(1, true)).expect(safe and s.wire == s.frozen and s.readyBytes == s.stamp)
    .then(physicalClaim).expect(safe and not(noABA) and s.wire == absent and not(last.called))
  run physical_drain_before_claim_run = physicalDelivered.then(submit(0)).then(takeAck)
    .expect(safe and s.accepted == absent and s.ack == s.frozen and s.wire == s.frozen)
    .then(publishAck(true)).then(physicalClaim)
    .expect(safe and last.result == "Refused" and s.ack == absent and s.reply == s.frozen)
    .then(read(2)).expect(safe and last.result == "Waiting" and s.reply == s.frozen)
    .then(read(1)).expect(safe and last.result == "Attached" and s.reply == s.frozen)
  run physical_ack_fault_run = physicalDelivered.then(takeAck).then(publishAck(false))
    .expect(safe and s.fault and s.accepted == absent and s.ack == absent and s.reply == absent and s.readyBytes != empty)
    .then(shutdown(false)).expect(safe and s.fault and not(s.retired) and s.readyBytes != empty)
  run physical_rotation_fault_run = physicalRequested.then(physicalClaim).then(rotate(false))
    .expect(safe and s.fault and s.readyBytes == s.frozen.stamp and s.pending == absent)
    .then(shutdown(true)).expect(safe and s.fault and s.retired and s.readyBytes == empty)
  run physical_stopped_open_run = physicalRequested.then(cut("stop"))
    .then(publish(1, true)).expect(safe and s.wire == s.frozen and s.readyBytes == s.frozen.stamp)
    .then(shutdown(true)).expect(safe and s.wire == s.frozen and s.readyBytes == empty)
  run physical_election_history_run = physicalInit.then(acquire(1)).then(acquire(2))
    .expect(last.result == "Held").then(probeLock(2)).expect(last.result == "Contended")
    .then(changeSelection(2)).then(cut("crash")).then(acquire(2))
    .expect(safe and s.stamp.profile == 2 and s.stamp.epoch == 2)
    .then(cut("crash")).then(acquire(1)).expect(safe and last.result == "HistoryLimit" and s.stamp.owner == 0)
    .then(probeLock(1)).expect(safe and last.result == "Acquired" and s.stamp.owner == 0)
  run physical_max_pending_run = physicalInit.then(acquire(1)).then(hostAttach(true)).then(maxGeneration)
    .then(publish(1, true)).then(freeze).then(submit(0)).then(physicalClaim).then(rotate(true))
    .then(changeSelection(2)).expect(safe and s.stamp.generation == 0 and s.pending == absent and s.readyBytes != empty)

  run physical_failed_ready_run = physicalInit.then(acquire(1)).then(hostAttach(true)).then(publish(1, false))
    .expect(safe and s.fault and not(s.accepting) and s.readyBytes == empty)
    .then(shutdown(true)).expect(safe and s.retired)
  run physical_expiry_after_claim_run = physicalRequested.then(physicalClaim).then(cut("expire")).then(rotate(true))
    .expect(safe and last.result == "Refused" and s.readyBytes.challenge == 2 and s.pending == absent)
  run physical_detach_after_claim_run = physicalRequested.then(physicalClaim).then(hostAttach(false)).then(rotate(true))
    .expect(safe and last.result == "Refused" and s.readyBytes.challenge == 2 and s.pending == absent)
  run physical_max_accepted_run = physicalInit.then(acquire(1)).then(hostAttach(true)).then(maxGeneration)
    .then(publish(1, true)).then(freeze).then(submit(0)).then(physicalClaim).then(rotate(true)).then(deliver(true))
    .then(changeSelection(1)).expect(safe and s.accepted == s.frozen and s.stamp.generation == MAX)
    .then(changeSelection(2)).expect(safe and s.accepted == absent and s.stamp.generation == 0)

  run physical_stopped_generation_run = physicalInit.then(acquire(1)).then(maxGeneration).then(cut("stop"))
    .then(stoppedGenerationProbe).expect(safe and last.result == "Refused" and s.stamp.generation == MAX)
  run physical_post_submit_takeover_run = physicalRequested.then(cut("crash")).then(acquire(2))
    .then(hostAttach(true)).then(publish(2, true)).then(physicalClaim)
    .expect(safe and not(noFence) and s.wire == absent and s.claimed == absent)
  run physical_pre_submit_takeover_run = physicalOpened.then(cut("crash")).then(acquire(2))
    .then(hostAttach(true)).then(publish(2, true)).then(submit(0)).then(physicalClaim)
    .expect(safe and last.result == "Refused" and last.arg == 2 and s.claimed == absent)

}
