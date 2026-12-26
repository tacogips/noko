// Independent finite model of the odin/voice decisions. It never reads the
// implementation. One unit is 80 samples (5 ms) of one constant amplitude, a
// window is two units and a tail is one unit, which stays pending until the
// next unit completes the window or a flush classifies it. odin/voice/replay drives the
// production parser, detector, frame decoder and release plan with each input
// and compares every field after every step.
module model {
  type Own = { spawned:bool, reaped:bool, outOpen:bool, errOpen:bool }
  type State = {
    level:int, maximum:int, preRoll:int, minimum:int, hangover:int,
    pend:List[int], ring:List[int], seg:List[int],
    voiced:int, silence:int, active:bool,
    emitted:List[List[int]], own:Own,
    // refuse: the next sink call fails. attempts, failed, frames and delivered
    // describe the latest step only.
    refuse:bool, attempts:int, failed:bool, frames:int, delivered:int
  }
  type Input = { op:str, arg:int, cut:int }

  pure val idleOwn: Own = { spawned:false, reaped:false, outOpen:false, errOpen:false }
  pure val blank: State = {
    level:-45, maximum:400, preRoll:2, minimum:2, hangover:2,
    pend:List(), ring:List(), seg:List(),
    voiced:0, silence:0, active:false,
    emitted:List(), own:idleOwn,
    refuse:false, attempts:0, failed:false, frames:0, delivered:0
  }

  var cur: State
  var inp: Input
  var status: str

  pure def mk(op: str, arg: int, cut: int): Input = { op:op, arg:arg, cut:cut }
  pure def lesser(x: int, y: int): int = if (x < y) x else y
  pure def clear(s: State): State =
    { ...s, pend:List(), ring:List(), seg:List(), voiced:0, silence:0, active:false, refuse:false }

  pure def configure(s: State, k: int): State = {
    val base = { ...clear(s), level:-45, maximum:400, preRoll:2, minimum:2, hangover:2 }
    if (k == 1) { ...base, maximum:3, preRoll:0 }
    else if (k == 2) { ...base, level:0 }
    else if (k == 3) { ...base, preRoll:4, minimum:4 }
    else if (k == 4) { ...base, maximum:4, preRoll:3, minimum:1, hangover:1 }
    else base
  }

  // Inclusive onset and release cutoffs as integer amplitudes.
  pure def cutoffOf(level: int, active: bool): int =
    if (level == 0) { if (active) 16423 else 32768 }
    else { if (active) 93 else 185 }

  pure def units(amp: int, n: int): List[int] =
    if (n == 2) List(amp, amp) else if (n == 1) List(amp) else List()

  pure def lastUnits(l: List[int], n: int): List[int] =
    if (l.length() <= n) l else l.slice(l.length() - n, l.length())

  // A segment long enough is offered to the sink once. A refusal consumes it and
  // fails the step: nothing after it is processed.
  pure def finish(s: State): State = {
    val keep = s.voiced >= s.minimum and s.seg.length() > 0
    val cleared = { ...s, seg:List(), voiced:0, silence:0, active:false }
    if (not(keep)) cleared
    else if (s.refuse) { ...cleared, refuse:false, failed:true, attempts:s.attempts + 1 }
    else { ...cleared, attempts:s.attempts + 1, emitted:s.emitted.append(s.seg) }
  }

  pure def takeStep(acc: { s:State, rem:int }, amp: int, speech: bool): { s:State, rem:int } =
    if (acc.rem == 0 or not(acc.s.active) or acc.s.failed) acc
    else {
      val s = acc.s
      val grab = lesser(acc.rem, s.maximum - s.seg.length())
      val filled = { ...s,
        seg: s.seg.concat(units(amp, grab)),
        voiced: if (speech) s.voiced + grab else s.voiced,
        silence: if (speech) 0 else s.silence + grab }
      val left = acc.rem - grab
      if (filled.seg.length() == filled.maximum or (not(speech) and filled.silence >= filled.hangover)) {
        val done = finish(filled)
        { s: if (speech and left > 0 and not(done.failed)) { ...done, active:true } else done, rem:left }
      } else { s:filled, rem:left }
    }

  pure def window(s: State, amp: int, n: int): State = {
    val speech = amp >= cutoffOf(s.level, s.active)
    val started =
      if (not(s.active) and speech) { ...s, active:true, seg:s.ring, ring:List() }
      else s
    if (not(started.active))
      { ...started, ring: lastUnits(started.ring.concat(units(amp, n)), lesser(started.preRoll, started.maximum - 1)) }
    else
      List(1, 2, 3).foldl({ s:started, rem:n }, (acc, _) => takeStep(acc, amp, speech)).s
  }

  pure def flushed(s: State): State = {
    val tailed =
      if (s.pend.length() == 0) s
      else window({ ...s, pend:List() }, s.pend[0], 1)
    if (tailed.active) finish(tailed) else tailed
  }

  // n units of one amplitude reach the detector. A completed window is
  // classified at once; a lone unit is retained, unless the window failed.
  // Only equal amplitudes are modelled across a window.
  pure def pushed(s: State, amp: int, n: int): State = {
    val total = s.pend.length() + n
    if (total < 2) { ...s, pend:List(amp) }
    else {
      val done = window({ ...s, pend:List() }, amp, 2)
      if (total == 3 and not(done.failed)) { ...done, pend:List(amp) } else done
    }
  }

  pure def mixed(s: State, amp: int): bool = s.pend.length() > 0 and s.pend[0] != amp

  pure def admitted(k: int): str =
    if (k == 0 or k == 3) "Ok" else if (k == 2) "Help" else "Usage"

  pure def applyInput(before: State, i: Input): { s:State, st:str } = {
    val s = { ...before, emitted:List(), attempts:0, failed:false, frames:0, delivered:0 }
    if (i.op == "config") { s:configure(s, i.arg), st:"Ok" }
    else if (i.op == "push" or i.op == "tail") {
      if (mixed(s, i.arg)) { s:s, st:"Unsupported" }
      else {
        val after = pushed(s, i.arg, if (i.op == "push") 2 else 1)
        { s:after, st: if (after.failed) "Failed" else "Ok" }
      }
    }
    else if (i.op == "flush") {
      val after = flushed(s)
      { s:after, st: if (after.failed) "Failed" else "Ok" }
    }
    else if (i.op == "refuse") { s:{ ...s, refuse:true }, st:"Ok" }
    else if (i.op == "stop") {
      // Reasons 0 (clean end) and 1 (cancelled) flush. Failures discard.
      val after = if (i.arg <= 1) flushed(s) else s
      { s:clear(after), st: if (after.failed) "Failed" else if (i.arg <= 1) "Flushed" else "Discarded" }
    }
    else if (i.op == "frame") {
      // The prefix is admitted or refused. An admitted frame is then delivered
      // once, with two bytes per sample.
      val legal = i.arg >= 2 and i.arg <= 1048576 and i.arg % 2 == 0
      { s:{ ...s, frames: if (legal) 1 else 0, delivered: if (legal) i.arg / 2 else 0 },
        st: if (legal) "Accepted" else "Refused" }
    }
    else if (i.op == "spawn")
      { s:{ ...s, own:{ spawned:true, reaped:false, outOpen:true, errOpen:true } }, st:"Ok" }
    else if (i.op == "release")
      { s:{ ...s, own:{ ...s.own, reaped:s.own.spawned, outOpen:false, errOpen:false } }, st:"Ok" }
    else if (i.op == "admit") { s:s, st:admitted(i.arg) }
    else { s:s, st:"Unknown" }
  }

  action init = all { cur' = blank, inp' = mk("init", 0, 0), status' = "Ok" }
  action act(i: Input): bool = {
    val r = applyInput(cur, i)
    all { cur' = r.s, inp' = i, status' = r.st }
  }

  action step = {
    nondet k = 0.to(12).oneOf()
    nondet x = 0.to(6).oneOf()
    nondet c = 0.to(4).oneOf()
    // A pending unit is completed with its own amplitude.
    val amp = if (cur.pend.length() > 0) cur.pend[0] else List(0, 4, 110, 184, 185, 200, 32768)[x]
    val frameLen = List(0, 1, 2, 3, 4, 1048576, 1048578)[x]
    act(
      if (k <= 3) mk("push", amp, 0)
      else if (k == 4) mk("tail", amp, 0)
      else if (k == 5) mk("flush", 0, 0)
      else if (k == 6) mk("stop", x % 6, 0)
      else if (k == 7) mk("frame", frameLen, c)
      else if (k == 8) mk("config", c, 0)
      else if (k == 9) mk("spawn", 0, 0)
      else if (k == 10) mk("release", 0, 0)
      else if (k == 11) mk("refuse", 0, 0)
      else mk("admit", x, 0)
    )
  }

  val safe = and {
    cur.seg.length() < cur.maximum or cur.seg.length() == 0,
    cur.ring.length() < cur.maximum,
    cur.ring.length() <= cur.preRoll,
    cur.emitted.select(e => e.length() > cur.maximum).length() == 0,
    inp.op == "release" implies (cur.own.reaped == cur.own.spawned and not(cur.own.outOpen) and not(cur.own.errOpen)),
    status == "Failed" implies (cur.attempts > 0 and not(cur.active) and cur.seg == List() and cur.pend == List()),
    status == "Discarded" implies cur.emitted == List()
  }

  action push(amp: int): bool = act(mk("push", amp, 0))
  action setup(k: int): bool = init.then(act(mk("config", k, 0)))

  run onset_boundary_run = init.then(push(184)).then(push(0))
    .expect(safe and cur.emitted == List() and not(cur.active))
    .then(push(185)).then(push(0))
    .expect(safe and cur.emitted.length() == 1)
  run hysteresis_run = init.then(push(200)).then(push(110))
    .expect(safe and cur.active)
    .then(push(0))
    .expect(safe and cur.emitted == List(List(200, 200, 110, 110, 0, 0)))
    .then(push(110)).expect(safe and not(cur.active))
  run pre_roll_order_run = setup(3).then(push(0)).then(push(4)).then(push(200))
    .expect(safe and cur.seg == List(0, 0, 4, 4, 200, 200))
    .then(push(0)).expect(safe and cur.emitted == List())
  run split_run = setup(1).then(push(200)).then(push(200))
    .expect(safe and cur.emitted == List(List(200, 200, 200)) and cur.seg == List(200))
    .then(push(200))
    .expect(safe and cur.emitted == List(List(200, 200, 200)) and cur.seg == List())
  run minimum_drop_run = setup(3).then(push(200)).then(push(0))
    .expect(safe and cur.emitted == List() and not(cur.active))
  run full_scale_run = setup(2).then(push(32768))
    .expect(safe and cur.active)
    .then(act(mk("flush", 0, 0)))
    .expect(safe and cur.emitted == List(List(32768, 32768)))
  run short_tail_run = init.then(act(mk("tail", 200, 0)))
    .expect(safe and cur.pend == List(200) and cur.seg == List())
    .then(act(mk("flush", 0, 0)))
    .expect(safe and cur.emitted == List() and cur.pend == List())
  run split_window_run = init.then(act(mk("tail", 200, 0))).then(act(mk("tail", 200, 0)))
    .expect(safe and cur.pend == List() and cur.seg == List(200, 200) and cur.voiced == 2)
    .then(act(mk("flush", 0, 0)))
    .expect(safe and cur.emitted == List(List(200, 200)))
  run carried_tail_run = init.then(act(mk("tail", 200, 0))).then(push(200))
    .expect(safe and status == "Ok" and cur.pend == List(200) and cur.seg == List(200, 200))
    .then(act(mk("flush", 0, 0)))
    .expect(safe and cur.emitted == List(List(200, 200, 200)))
  run failed_sink_run = setup(1).then(push(200)).then(act(mk("refuse", 0, 0))).then(push(200))
    .expect(safe and status == "Failed" and cur.attempts == 1 and cur.emitted == List())
    .expect(not(cur.active) and cur.seg == List() and cur.pend == List())
  run single_flush_run = init.then(push(200)).then(act(mk("flush", 0, 0)))
    .expect(safe and cur.emitted == List(List(200, 200)))
    .then(act(mk("flush", 0, 0))).expect(safe and cur.emitted == List())
  run cancel_run = init.then(push(200)).then(act(mk("stop", 1, 0)))
    .expect(safe and status == "Flushed" and cur.emitted == List(List(200, 200)))
  run partial_end_run = init.then(push(200)).then(act(mk("stop", 2, 0)))
    .expect(safe and status == "Discarded" and cur.emitted == List())
  run fragmented_frame_run = init.then(act(mk("frame", 4, 1)))
    .expect(safe and status == "Accepted" and cur.frames == 1 and cur.delivered == 2)
    .then(act(mk("frame", 1048576, 3)))
    .expect(status == "Accepted" and cur.frames == 1 and cur.delivered == 524288)
    .then(act(mk("frame", 3, 2))).expect(status == "Refused" and cur.frames == 0)
    .then(act(mk("frame", 0, 4))).expect(status == "Refused")
    .then(act(mk("frame", 1048578, 0))).expect(status == "Refused")
  run admission_run = init.then(act(mk("admit", 0, 0))).expect(status == "Ok")
    .then(act(mk("admit", 1, 0))).expect(status == "Usage")
    .then(act(mk("admit", 2, 0))).expect(status == "Help")
    .then(act(mk("admit", 3, 0))).expect(status == "Ok")
    .then(act(mk("admit", 4, 0))).expect(status == "Usage")
    .then(act(mk("admit", 5, 0))).expect(status == "Usage")
    .then(act(mk("admit", 6, 0))).expect(status == "Usage")
  run reap_run = init.then(act(mk("spawn", 0, 0)))
    .expect(cur.own.outOpen and cur.own.errOpen and not(cur.own.reaped))
    .then(act(mk("release", 0, 0)))
    .expect(safe and cur.own.reaped and not(cur.own.outOpen) and not(cur.own.errOpen))
    .then(act(mk("release", 0, 0)))
    .expect(safe and cur.own.reaped and not(cur.own.outOpen) and not(cur.own.errOpen))
}
