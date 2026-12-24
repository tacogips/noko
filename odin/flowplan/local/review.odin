package local

import "core:mem"
import "core:unicode/utf8"
import fp ".."
import fr "../../flowrun"

Review_Job :: struct {
 grant: fr.Grant,
 id: fr.Review_Identity,
 input: string,
 deadline_ms: u64,
}
Review_Completion :: struct {
 id: fr.Review_Identity,
 status: fr.Status,
 verdict: fr.Review_Verdict,
 n: int,
 bytes: [fr.MAX_TEXT_BYTES]u8,
}
Review_Driver :: struct {
 ctx: rawptr,
 device, inode: u64,
 now_ms: proc(rawptr) -> u64,
 cancelled: proc(rawptr) -> bool,
 lease: proc(rawptr, fr.Grant, u64, u64) -> bool,
 start: proc(rawptr, ^Review_Job) -> bool,
 poll: proc(rawptr, ^Review_Job) -> bool,
 stop: proc(rawptr, ^Review_Job),
 join: proc(rawptr, ^Review_Job) -> Review_Completion,
 wait: proc(rawptr, u64),
}
// Only the serial caller may operate the handle. Driver hooks borrow the
// dispatch and may not modify it or call back into this API.
@(private)
Review_State :: struct {
 plan: ^fp.Plan,
 view: View,
 scheduler: fr.Sched,
 gate: fr.Review_Gate,
 driver: Review_Driver,
 grant: fr.Grant,
 allocator: mem.Allocator,
 started_ms, deadline_ms: u64,
 grant_storage: []u8,
 charges: u64,
 cause: Review_Cause,
 seed: string,
 incoming: [fr.MAX_TEXT_BYTES]u8,
 incoming_len: int,
 use_seed: bool,
 joined_failure: bool,
 prompt: [fr.MAX_JOINED_BYTES]u8,
 job: Review_Job,
}

Review_Handle :: struct #align(align_of(Review_State)) {_: [size_of(Review_State)]u8}

Review_Cause :: enum u8 {
 None, Paused, Convergence, Succeeded, Failed, Step_Limit,
 Timeout, Cancelled, Denied, Internal, Out_Of_Memory,
}
Review_Report :: struct {
 cause: Review_Cause,
 accepted: bool,
 used: u32,
 charges, revision, run_id: u64,
 has_pending: bool,
 pending: fr.Review_Role,
}

@(private)
review_config :: proc(p: ^fp.Plan, caps: fp.Capabilities, cfg: fr.Run_Config, driver: Review_Driver) -> fp.Diagnostic {
 d := preflight(p, caps, cfg, fr.Host{now_ms=driver.now_ms, start=bridge_start, join=bridge_join}, review = true)
 if d.code != .None {return d}
 if driver.cancelled == nil || driver.lease == nil || driver.start == nil ||
    driver.poll == nil || driver.stop == nil || driver.join == nil || driver.wait == nil {
  return config_error(.Internal, "driver")
 }
 return {}
}

@(private)
review_free_grant :: proc(storage: []u8, a: mem.Allocator) {
 if len(storage) > 0 {mem.zero_explicit(raw_data(storage), len(storage))}
 delete(storage, a)
}

// Prepare the new authority without altering the current attempt on failure.
@(private)
review_attempt :: proc(s: ^Review_State, cfg: fr.Run_Config, driver: Review_Driver, bound: fr.Review_Gate, retry := false) -> fp.Diagnostic {
 g := cfg.grant^
 fields := [4]string{g.executable, g.working_dir, g.home, g.model}
 storage, err := make([]u8, len(g.executable)+len(g.working_dir)+len(g.home)+len(g.model), s.allocator)
 if err != nil {return config_error(.Out_Of_Memory, "grant")}
 committed := false
 defer if !committed {review_free_grant(storage, s.allocator)}
 offset := 0
 for &field in fields {
  n := copy(storage[offset:], transmute([]u8)field)
  field = string(storage[offset:offset+n])
  offset += n
 }
 grant := g
 grant.executable, grant.working_dir, grant.home, grant.model = fields[0], fields[1], fields[2], fields[3]
 if driver.cancelled(driver.ctx) {return config_error(.Denied, "cancelled")}
 now := driver.now_ms(driver.ctx)
 if now > max(u64)-cfg.deadline_ms {return config_error(.Usage, "deadline_ms")}
 leased := driver.lease(driver.ctx, grant, driver.device, driver.inode)
 if driver.cancelled(driver.ctx) {return config_error(.Denied, "cancelled")}
 after := driver.now_ms(driver.ctx)
 if after < now || after >= now + cfg.deadline_ms {return config_error(.Denied, "deadline_ms")}
 if !leased {return config_error(.Denied, "lease")}

 gate := bound
 if retry {
  restarted: bool
  gate, restarted = fr.review_restart(&s.gate)
  if !restarted {return config_error(.Internal, "retry")}
 }
 summary, _ := fp.summary(s.plan)
 scheduler, ok := fr.sched_init(s.view.plan, cfg.run_id, min(cfg.max_steps, summary.max_issues))
 if !ok {return config_error(.Internal, "scheduler")}
 scheduler.ready = gate.steps[int(gate.pending)]
 review_free_grant(s.grant_storage, s.allocator)
 s.grant_storage, s.grant, s.driver = storage, grant, driver
 s.started_ms, s.deadline_ms = now, now + cfg.deadline_ms
 s.gate, s.scheduler, s.cause = gate, scheduler, .None
 s.joined_failure = false
 s.use_seed = gate.pending != .Repair
 if s.use_seed {
  mem.zero_explicit(&s.incoming, size_of(s.incoming))
  s.incoming_len = 0
 }
 committed = true
 return {}
}

review_begin :: proc(p: ^fp.Plan, roles: [4]fp.Step_Index, caps: fp.Capabilities, cfg: fr.Run_Config, driver: Review_Driver, a: mem.Allocator) -> (^Review_Handle, fp.Diagnostic) {
 d := review_config(p, caps, cfg, driver)
 if d.code != .None {return nil, d}
 if !review_shape_valid(p, roles) {return nil, config_error(.Usage, "roles")}
 if a.procedure == nil {return nil, config_error(.Out_Of_Memory, "allocator")}
 steps: [4]u32
 for role, i in roles {steps[i] = u32(role)}
 gate: fr.Review_Gate
 if !fr.review_bind(&gate, steps) {return nil, config_error(.Internal, "roles")}
 h, err := new(Review_Handle, a)
 if err != nil {return nil, config_error(.Out_Of_Memory, "allocator")}
 s := (^Review_State)(h)
 s.plan, s.allocator = p, a
 v, code := make_view(p, a)
 if code != .None {review_release(h); return nil, config_error(code, "plan")}
 s.view = v
 s.view.plan.admitted = true
 summary, _ := fp.summary(p)
 entry, _ := fp.step(p, summary.entry)
 s.seed, d = fp.literal(p, entry.node)
 if d.code == .None {d = review_attempt(s, cfg, driver, gate)}
 if d.code != .None {review_release(h); return nil, d}
 return h, {}
}

review_release :: proc(h: ^Review_Handle) {
 if h == nil {return}
 s := (^Review_State)(h)
 a := s.allocator
 release_view(&s.view)
 review_free_grant(s.grant_storage, a)
 mem.zero_explicit(h, size_of(Review_Handle))
 free(h, a)
}

review_retry :: proc(h: ^Review_Handle, caps: fp.Capabilities, cfg: fr.Run_Config, driver: Review_Driver) -> fp.Diagnostic {
 if h == nil {return config_error(.Internal, "handle")}
 s := (^Review_State)(h)
 if !fr.review_retry_allowed(&s.gate, &s.scheduler, s.cause == .Convergence) {return config_error(.Usage, "retry")}
 if cfg.run_id <= s.scheduler.run_id {return config_error(.Usage, "run_id")}
 d := review_config(s.plan, caps, cfg, driver)
 if d.code != .None {return d}
 if driver.device != s.driver.device || driver.inode != s.driver.inode || cfg.grant.working_dir != s.grant.working_dir {
  return config_error(.Denied, "lease")
 }
 return review_attempt(s, cfg, driver, {}, true)
}

review_skip :: proc(h: ^Review_Handle) -> fp.Diagnostic {
 return config_error(.Usage, "skip")
}

@(private)
review_report :: proc(s: ^Review_State, cause: Review_Cause) -> Review_Report {
 pending := cause == .None || cause == .Paused || cause == .Convergence || cause == .Step_Limit
 return {cause=cause, accepted=s.gate.accepted, used=s.scheduler.used, charges=s.charges,
         revision=s.gate.revision, run_id=s.scheduler.run_id, has_pending=pending,
         pending=s.gate.pending if pending else .Verify}
}

@(private)
review_boundary :: proc(s: ^Review_State) -> (Review_Cause, u64) {
 d := s.driver
 if d.cancelled(d.ctx) {return .Cancelled, 0}
 now := d.now_ms(d.ctx)
 if now < s.started_ms || now >= s.deadline_ms {return .Timeout, 0}
 return .None, s.deadline_ms-now
}

@(private)
review_status :: proc(status: fr.Status) -> Review_Cause {
 switch status {
 case .Ok: return .None
 case .Failed: return .Failed
 case .Cancelled: return .Cancelled
 case .Timed_Out: return .Timeout
 case .Out_Of_Memory: return .Out_Of_Memory
 case .Internal: return .Internal
 }
 return .Internal
}

// A started job goes through exactly one join. Revocation before that join
// requests stop while its descriptor and prompt are still intact.
@(private)
review_dispatch :: proc(s: ^Review_State, expected: fr.Review_Identity) -> Review_Cause {
 d := s.driver
 defer {
  s.job = {}
  mem.zero_explicit(&s.prompt, size_of(s.prompt))
 }
 leased := d.lease(d.ctx, s.grant, d.device, d.inode)
 cause, left := review_boundary(s)
 if cause != .None {return cause}
 if !leased {return .Denied}
 started := d.start(d.ctx, &s.job)
 cause, left = review_boundary(s)
 if !started {return .Failed if cause == .None else cause}

 for cause == .None {
  ready := d.poll(d.ctx, &s.job)
  cause, left = review_boundary(s)
  if ready || cause != .None {break}
  d.wait(d.ctx, min(left, 1))
  cause, left = review_boundary(s)
 }
 if cause != .None {d.stop(d.ctx, &s.job)}
 completion := d.join(d.ctx, &s.job)
 defer mem.zero_explicit(&completion, size_of(completion))
 if cause != .None {return cause}
 cause, _ = review_boundary(s)
 if cause != .None {return cause}
 leased = d.lease(d.ctx, s.grant, d.device, d.inode)
 cause, _ = review_boundary(s)
 if cause != .None {return cause}
 if !leased {return .Denied}
 if completion.id != expected {return .Failed}
 cause = review_status(completion.status)
 if cause != .None {
  s.joined_failure = completion.status == .Failed
  return cause
 }
 if completion.n < 0 || completion.n > len(completion.bytes) {return .Failed}
 payload := completion.bytes[:completion.n]
 if !utf8.valid_string(string(payload)) {return .Failed}
 for b in payload {if b == 0 {return .Failed}}
 cause, _ = review_boundary(s)
 if cause != .None {return cause}
 if !fr.review_settle(&s.gate, &s.scheduler, expected.ticket, expected.role, expected.revision, completion.verdict) {
  return .Failed
 }
 s.incoming_len = copy(s.incoming[:], payload)
 s.use_seed = false
 return .None
}

review_advance :: proc(h: ^Review_Handle, slice: u32, convergence := false) -> Review_Report {
 if h == nil {return {cause=.Internal}}
 s := (^Review_State)(h)
 if s.cause != .None {return review_report(s, s.cause)}
 first := s.scheduler.used
 for {
  cause, _ := review_boundary(s)
  if cause != .None {s.cause = cause; break}
  role := s.gate.pending
  if s.scheduler.used == s.scheduler.limit {
   _, issued := fr.review_issue(&s.gate, &s.scheduler, role)
   s.cause = .Step_Limit if !issued && s.scheduler.cause == .Step_Limit else .Internal
   break
  }
  if convergence {s.cause = .Convergence; break}
  if s.scheduler.used-first == slice {return review_report(s, .Paused)}
  if s.charges == max(u64) {s.cause = .Internal; break}
  incoming := s.seed if s.use_seed else string(s.incoming[:s.incoming_len])
  projected, d := fp.project(s.plan, fp.Step_Index(s.scheduler.ready), incoming)
  if d.code != .None || len(projected.first)+len(projected.second) > len(s.prompt) {
   s.cause = .Failed
   break
  }
  cause, _ = review_boundary(s)
  if cause != .None {s.cause = cause; break}
  ticket, issued := fr.review_issue(&s.gate, &s.scheduler, role)
  if !issued {s.cause = .Internal; break}
  s.charges += 1
  n := copy(s.prompt[:], transmute([]u8)projected.first)
  n += copy(s.prompt[n:], transmute([]u8)projected.second)
  id := fr.Review_Identity{ticket=ticket, role=role, device=s.driver.device, inode=s.driver.inode, revision=s.gate.revision}
  s.job = {grant=s.grant, id=id, input=string(s.prompt[:n]), deadline_ms=s.deadline_ms}
  cause = review_dispatch(s, id)
  if cause != .None {s.cause = cause; break}
  if s.gate.accepted {s.cause = .Succeeded; break}
 }
 if s.gate.live || !fr.sched_terminal(&s.scheduler) {
  term := fr.Term.Failed
  #partial switch s.cause {
  case .Cancelled: term = .Cancelled
  case .Timeout: term = .Timeout
  case .Internal: term = .Internal
  case .Out_Of_Memory: term = .Out_Of_Memory
  case:
  }
  if s.gate.live {
   if !fr.review_fail(&s.gate, &s.scheduler, s.gate.ticket, term, s.joined_failure) {
    s.cause = .Internal
   }
  } else {
   fr.sched_stop(&s.scheduler, term)
  }
 }
 return review_report(s, s.cause)
}
