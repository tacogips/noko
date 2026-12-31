// One serialized Open; tokens survive process death and selection changes.
module owner {
  type Stamp = { owner: int, epoch: int, lock: int, generation: int, profile: int, challenge: int }
  type Request = { stamp: Stamp, nonce: int, chain: bool, materialized: bool, live: bool }
  type Event = { op: str, arg: int, input: Request, result: str, echoed: Request }

  pure val MAX = 18446744073709551615
  pure val empty: Stamp = { owner: 0, epoch: 0, lock: 0, generation: 0, profile: 0, challenge: 0 }
  pure val absent: Request = { stamp: empty, nonce: 0, chain: false, materialized: false, live: false }
  pure def event(op: str, arg: int, input: Request, result: str, echoed: Request): Event =
    { op: op, arg: arg, input: input, result: result, echoed: echoed }

  var s: { stamp: Stamp, ready: Stamp, frozen: Request, wire: Request, claimed: Request, pending: Request,
           accepted: Request, reply: Request, attached: Request, submittedAt: int, expired: bool, accepting: bool }
  var last: Event

  action init = all {
    s' = { stamp: empty.with("lock", 1), ready: empty, frozen: absent, wire: absent,
           claimed: absent, pending: absent, accepted: absent, reply: absent, attached: absent,
           submittedAt: 0, expired: false, accepting: true },
    last' = event("init", 0, absent, "None", absent),
  }

  action acquire(who: int): bool = {
    val free = s.stamp.owner == 0 and s.stamp.epoch < 2
    val nextStamp = { owner: who, epoch: s.stamp.epoch + 1, lock: s.stamp.lock,
                 generation: 1, profile: 1, challenge: 1 }
    all {
      s' = if (free) s.with("stamp", nextStamp).with("accepting", true) else s,
      last' = event("lock", who, absent, if (free) "Elected" else "Held", absent),
    }
  }

  action publish(who: int, written: bool): bool = {
    val ok = who == s.stamp.owner and s.accepting and s.stamp.generation != 0 and written
    all {
      s' = s.with("ready", if (who != s.stamp.owner) s.ready else if (ok) s.stamp else empty),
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
      s.frozen != absent, s.wire == absent, s.claimed == absent, s.pending == absent,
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
      s.stamp.owner != 0, s.wire != absent, s.claimed == absent,
      s' = s.with("wire", absent).with("claimed", if (ok) s.wire else absent),
      last' = event("consume", s.submittedAt, s.wire, if (ok) "Claimed" else "Refused", absent),
    }
  }

  action rotate(written: bool): bool = {
    val ok = written and s.accepting and s.ready == s.stamp and bound(s.claimed, s.stamp, s.expired)
    val nextStamp = s.stamp.with("challenge", 2)
    all {
      s.claimed != absent,
      s' = if (ok) s.with("stamp", nextStamp).with("ready", nextStamp).with("claimed", absent).with("pending", s.claimed)
        else s.with("claimed", absent).with("ready", empty).with("accepting", false),
      last' = event("rotate", if (written) 1 else 0, s.claimed, if (ok) "Pending" else "Refused", absent),
    }
  }

  action accept: bool = {
    val ok = s.accepting and bound(s.pending, s.stamp, s.expired)
    all {
      s.pending != absent,
      s' = s.with("pending", absent).with("accepted", if (ok) s.pending else absent),
      last' = event("accept", 0, s.pending, if (ok) "Accepted" else "Refused", absent),
    }
  }

  action reply: bool = {
    val ok = s.accepting and bound(s.accepted, s.stamp, s.expired)
    all {
      s.accepted != absent, s.reply == absent,
      s' = s.with("reply", if (ok) s.accepted else absent),
      last' = event("reply", 0, s.accepted, if (ok) "Replied" else "Refused", if (ok) s.accepted else absent),
    }
  }

  action read(nonce: int): bool = {
    val ok = s.accepting and s.ready == s.stamp and bound(s.reply, s.ready, s.expired)
      and s.reply == s.frozen and s.reply.nonce == nonce
    all {
      s.reply != absent,
      s' = s.with("reply", absent).with("attached", if (ok) s.reply else absent),
      last' = event("read", nonce, s.reply, if (ok) "Attached" else "Refused", absent),
    }
  }

  action deliver: bool = {
    val ok = s.accepting and s.attached == s.accepted and bound(s.attached, s.stamp, s.expired)
    all {
      s.frozen != absent,
      s' = s,
      last' = event("deliver", 0, s.attached, if (ok) "Delivered" else "Refused", absent),
    }
  }

  action changeSelection(profile: int): bool = {
    val changed = s.stamp.profile != profile
    val gen = if (not(changed)) s.stamp.generation
      else if (s.stamp.generation == MAX) 0 else s.stamp.generation + 1
    val nextStamp = s.stamp.with("profile", profile).with("generation", gen)
    all {
      s.stamp.owner != 0, s.accepting, s.stamp.generation != 0,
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
    s' = s.with("stamp", s.stamp.with("generation", MAX)).with("ready", empty),
    last' = event("generationBoundary", 0, absent, "Max", absent),
  }

  action cut(kind: str): bool = all {
    s.stamp.owner != 0,
    kind != "replaceLock" or s.stamp.lock == 1,
    s' = if (kind == "expire") s.with("expired", true)
      else if (kind == "stop") s.with("accepting", false).with("ready", empty)
      else s.with("accepting", false).with("ready", empty).with("claimed", absent).with("pending", absent).with("accepted", absent)
        .with("stamp", s.stamp.with("owner", 0).with("lock", if (kind == "replaceLock") 2 else s.stamp.lock)),
    last' = event(kind, 0, absent, "Cut", absent),
  }

  action step = any {
    acquire(1), acquire(2), publish(1, true), publish(2, true), publish(1, false), publish(2, false),
    freeze, submit(0), submit(1), submit(2), submit(3), consume, rotate(true), rotate(false), accept, reply, read(1), read(2),
    deliver, changeSelection(1), changeSelection(2), maxGeneration,
    cut("expire"), cut("stop"), cut("crash"), cut("replaceLock"),
  }

  val safe = and {
    s.ready == empty or (s.ready == s.stamp and s.stamp.owner != 0 and s.accepting and s.stamp.generation != 0),
    s.claimed == absent or (bound(s.claimed, s.stamp, false) and s.claimed.stamp.challenge == s.stamp.challenge),
    s.pending == absent or (bound(s.pending, s.stamp, false) and s.pending.stamp.challenge == 1 and s.stamp.challenge == 2),
    s.accepted == absent or bound(s.accepted, s.stamp, false),
    last.result == "Replied" implies last.echoed == last.input,
    last.result == "Attached" implies (s.attached == s.frozen and s.ready == s.stamp and bound(s.attached, s.ready, s.expired)),
    last.result == "Delivered" implies (s.accepting and s.attached == s.accepted and bound(s.attached, s.stamp, s.expired)),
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
    .then(publish(1, true)).then(freeze)
  action requested = opened.then(submit(0))
  action waiting = requested.then(consume).then(rotate(true))
  action replied = waiting.then(accept).then(reply)

  run attach_run = replied.then(read(1)).expect(safe and not(noAttach))
    .then(deliver).expect(last.result == "Delivered").then(cut("stop"))
    .then(deliver).expect(safe and last.result == "Refused")
  run fence_run = requested.then(cut("crash")).then(acquire(2)).then(publish(2, true))
    .then(consume).expect(safe and not(noFence) and s.stamp.lock == 1)
  run pre_submit_takeover_run = opened.then(cut("crash")).then(acquire(2)).then(publish(2, true))
    .then(submit(0)).then(consume).expect(safe and last.result == "Refused" and last.arg == 2)
  run aba_run = requested.then(changeSelection(2)).then(changeSelection(1)).then(publish(1, true))
    .then(consume).expect(safe and not(noABA))
  run replay_challenge_run = waiting.then(accept).then(submit(0)).then(consume)
    .expect(safe and last.result == "Refused" and s.stamp.challenge == 2 and s.accepted != absent)
  run failed_rotation_run = requested.then(consume).then(rotate(false))
    .expect(safe and last.result == "Refused" and s.pending == absent and s.ready == empty)
  run expired_rotation_run = requested.then(consume).then(cut("expire")).then(rotate(true))
    .expect(safe and last.result == "Refused" and s.pending == absent)
  run replaced_lock_run = requested.then(cut("replaceLock")).then(acquire(2)).then(publish(2, true))
    .then(consume).expect(safe and last.result == "Refused" and s.stamp.lock == 2)
  run publication_run = init.then(acquire(1)).then(acquire(2)).expect(last.result == "Held")
    .then(publish(2, true)).then(publish(1, false)).expect(safe and s.ready == empty)
  run expired_submit_run = requested.then(cut("expire")).then(consume).expect(safe and last.result == "Refused")
  run expired_pending_run = waiting.then(cut("expire")).then(accept).expect(safe and last.result == "Refused")
  run expired_accept_run = waiting.then(accept).then(cut("expire")).then(reply).expect(safe and last.result == "Refused")
  run expired_reply_run = replied.then(cut("expire")).then(read(1)).expect(safe and last.result == "Refused")
  run expired_delivery_run = replied.then(read(1)).then(cut("expire")).then(deliver).expect(safe and last.result == "Refused")
  run wrong_nonce_run = replied.then(read(2)).expect(safe and last.result == "Refused")
  run bad_chain_run = opened.then(submit(1)).then(consume).expect(safe and last.result == "Refused")
  run bad_profile_run = opened.then(submit(2)).then(consume).expect(safe and last.result == "Refused")
  run generation_max_run = init.then(acquire(1)).then(maxGeneration).then(publish(1, true)).then(freeze)
    .then(submit(0)).then(consume).then(rotate(true)).then(accept)
    .then(changeSelection(1)).expect(safe and s.stamp.generation == MAX and s.accepted != absent)
    .then(changeSelection(2)).expect(safe and s.stamp.generation == 0 and s.accepted == absent)
}
