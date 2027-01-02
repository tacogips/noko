#+build darwin
package cli

// Durable `workflow review-run --store`. The route is chosen only by a leading
// --store. Parsing, the verifier contract read, plan admission and the lease
// all finish before the store is touched. The host seals the exact plan bytes
// admitted here, so no second read can change the shape that was checked. The
// durable host lives in runhost. This file only parses, admits, adapts the
// leased driver and renders committed facts. Evidence hooks are trusted local
// code selected by the caller. No flag or file can supply them.

import "core:c"
import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import fp "../../flowplan"
import local "../../flowplan/local"
import fr "../../flowrun"
import rp "../../reviewpersist"
import rs "../../runstate"
import rhost "../../runhost"
import ph ".."

REVIEW_PERSIST_HELP :: "usage: noko workflow review-run --store ROOT --run-id ID --verifier-contract PATH [--review-target design|implementation] [--resume] [--pause-at-review | --skip-review HEAD] --verify ID --review ID --repair ID --accept ID --authorize-launch --review-driver ABS --workdir ABS --home ABS [--max-steps N] [--deadline-ms MS] FILE\n"

// Parsed durable prefix. Strings borrow argv.
@(private)
Persist_Args :: struct {
 root: string,
 run_id: u64,
 contract_path: string,
 resume: bool,
 action: rhost.Review_Action,
 head: [32]u8,
 suffix: []string,
 target: rp.Target,
}

// Exactly 64 lowercase hex digits of a nonzero chain digest.
@(private)
persist_head :: proc(text: string) -> (head: [32]u8, ok: bool) {
 if len(text) != 64 {return {}, false}
 for i in 0..<64 {
  ch := text[i]
  digit: u8
  switch ch {
  case '0'..='9': digit = ch - '0'
  case 'a'..='f': digit = ch - 'a' + 10
  case: return {}, false
  }
  head[i/2] = head[i/2] << 4 | digit
 }
 return head, head != ([32]u8{})
}

// The plan bytes admitted once. The platform snapshot hands out copies.
@(private)
Persist_Source :: struct {
 bytes: []u8,
}

// Borrowed adapter from the planhost leased driver to the runhost one. The job
// copy lives here from start through join.
@(private)
Persist_Driver :: struct {
 inner: local.Review_Driver,
 job: local.Review_Job,
}

// ---- Trusted evidence -------------------------------------------------------
// The production hooks are the scoped tree digest, the contract verifier
// runner and the finding parser in review_trusted_darwin.odin. Their state is
// bound by review_persist_main after admission and never by a flag, a file or
// the environment. Without state they fail closed. A missing proof retires the
// run through the failure rules and never approves it.

@(private)
review_trusted_tree :: proc(ctx: rawptr) -> (digest: [32]u8, ok: bool) {
 s := (^Trusted_State)(ctx)
 if s == nil {return {}, false}
 return trusted_tree(s)
}

@(private)
review_trusted_proof :: proc(ctx: rawptr, tree: [32]u8) -> (digest: [32]u8, ok: bool) {
 s := (^Trusted_State)(ctx)
 if s == nil {return {}, false}
 return trusted_proof(s, tree)
}

@(private)
review_trusted_findings :: proc(ctx: rawptr, reply: []u8, dst: []rp.Finding) -> (n: int, ok: bool) {
 if ctx == nil {return 0, false}
 return trusted_findings(reply, dst)
}

review_trusted_hooks :: proc() -> rhost.Review_Hooks {
 return rhost.Review_Hooks{
  tree = review_trusted_tree, proof = review_trusted_proof, findings = review_trusted_findings,
  targeted = review_trusted_targeted,
 }
}

// ---- Parsing ----------------------------------------------------------------

// --store ROOT --run-id ID --verifier-contract PATH [--review-target design|implementation]
// [--resume] [--pause-at-review | --skip-review HEAD] and then the shared suffix.
// Skipping a pending review requires --resume. All options have fixed positions.
@(private)
persist_parse :: proc(tail: []string) -> (args: Persist_Args, ok: bool) {
 if len(tail) < 7 || tail[0] != "--store" || tail[2] != "--run-id" || tail[4] != "--verifier-contract" {return}
 if !rhost.root_spelling_ok(tail[1]) || !valid_file_arg(tail[5]) {return}
 id, id_ok := rhost.canonical_run_id(tail[3])
 if !id_ok {return}
 args = Persist_Args{root = tail[1], run_id = id, contract_path = tail[5], suffix = tail[6:]}
 if args.suffix[0] == "--review-target" {
  if len(args.suffix) < 2 {return {}, false}
  target, known := rp.target_parse(args.suffix[1])
  if !known {return {}, false}
  args.target = target
  args.suffix = args.suffix[2:]
 }
 if len(args.suffix) > 0 && args.suffix[0] == "--resume" {
  args.resume = true
  args.suffix = args.suffix[1:]
 }
 if len(args.suffix) > 0 && args.suffix[0] == "--pause-at-review" {
  args.action = .Pause
  args.suffix = args.suffix[1:]
 } else if len(args.suffix) > 0 && args.suffix[0] == "--skip-review" {
  if !args.resume || len(args.suffix) < 2 {return {}, false}
  head, head_ok := persist_head(args.suffix[1])
  if !head_ok {return {}, false}
  args.action, args.head = .Skip, head
  args.suffix = args.suffix[2:]
 }
 if len(args.suffix) == 0 {return {}, false}
 // A duplicate or misplaced selection is usage.
 for token in args.suffix {
  if token == "--review-target" {return {}, false}
 }
 // Limits are fixed by the journal. A resume may not override them.
 if args.resume {
  for token in args.suffix[:len(args.suffix) - 1] {
   if token == "--max-steps" || token == "--deadline-ms" {return {}, false}
  }
 }
 return args, true
}

// ---- Verifier contract ------------------------------------------------------

// Read once, never through a final link, regular file only, bounded.
@(private)
persist_read_file :: proc(path: string, a: mem.Allocator) -> (data: []u8, ok: bool) {
 cpath, err := strings.clone_to_cstring(path, a)
 if err != nil {return}
 defer delete(cpath, a)
 fd := posix.open(cpath, {.CLOEXEC, .NOFOLLOW})
 if fd < 0 {return}
 defer posix.close(fd)
 info: posix.stat_t
 if posix.fstat(fd, &info) != .OK || !posix.S_ISREG(info.st_mode) || info.st_size < 0 || info.st_size > rp.MAX_CONTRACT_BYTES {return}
 size := int(info.st_size)
 buf, merr := make([]u8, size + 1, a)
 if merr != nil {return}
 got := 0
 for got < len(buf) {
  want := c.size_t(uint(len(buf)) - uint(got))
  n := int(posix.read(fd, raw_data(buf[got:]), want))
  if n < 0 {
   delete(buf, a)
   return
  }
  if n == 0 {break}
  got += n
 }
 // A file that grew while it was read is rejected rather than truncated.
 if got != size {
  delete(buf, a)
  return
 }
 return buf[:size], true
}

// ---- Plan source ------------------------------------------------------------

// The flowplan schema admits root maxIssues and step input. The closed flowrun
// schema that the journal compiles has neither. The admitted bytes were already
// accepted by the strict flowplan reader, so the flowrun view only removes
// those two members and the repair step's outgoing transition, which closes a
// cycle the acyclic flowrun graph rejects, and copies every other byte. The host seals
// this view, and resume hashes the same view, so the sealed plan is the plan
// that was checked. Any shape this scanner does not understand fails closed.
@(private)
pj_ws :: proc(d: []u8, at: int) -> int {
 i := at
 for i < len(d) && (d[i] == ' ' || d[i] == '\t' || d[i] == '\n' || d[i] == '\r') {i += 1}
 return i
}

// Index just past the string whose opening quote is at `at`.
@(private)
pj_string_end :: proc(d: []u8, at: int) -> (end: int, ok: bool) {
 i := at + 1
 for i < len(d) && d[i] != '"' {
  if d[i] == '\\' {i += 1}
  i += 1
 }
 if i >= len(d) {return}
 return i + 1, true
}

// Index just past one JSON value starting at or after `at`.
@(private)
pj_skip :: proc(d: []u8, at: int) -> (end: int, ok: bool) {
 i := pj_ws(d, at)
 start := i
 depth := 0
 for i < len(d) {
  switch d[i] {
  case '"':
   e, good := pj_string_end(d, i)
   if !good {return}
   i = e
   if depth == 0 {return i, true}
   continue
  case '{', '[':
   depth += 1
  case '}', ']':
   if depth == 0 {return i, i > start}
   depth -= 1
   if depth == 0 {return i + 1, true}
  case ',', ' ', '\t', '\n', '\r':
   if depth == 0 {return i, i > start}
  }
  i += 1
 }
 return i, depth == 0 && i > start
}

// The fromStepId string of the transition object that opens at `at`, or empty.
@(private)
pj_from_step :: proc(d: []u8, at: int) -> string {
 i := pj_ws(d, at)
 if i >= len(d) || d[i] != '{' {return ""}
 i += 1
 for i < len(d) {
  i = pj_ws(d, i)
  if i >= len(d) || d[i] == '}' {return ""}
  if d[i] == ',' {
   i += 1
   continue
  }
  if d[i] != '"' {return ""}
  key_end, key_ok := pj_string_end(d, i)
  if !key_ok {return ""}
  key := string(d[i + 1:key_end - 1])
  i = pj_ws(d, key_end)
  if i >= len(d) || d[i] != ':' {return ""}
  i = pj_ws(d, i + 1)
  if i >= len(d) {return ""}
  e, skipped := pj_skip(d, i)
  if !skipped {return ""}
  if key == "fromStepId" && d[i] == '"' {return string(d[i + 1:e - 1])}
  i = e
 }
 return ""
}

// Level 0 is the root object, level 1 is one step object. The repair step loses
// its outgoing transition in the view. The closed flowrun graph is acyclic and
// the review gate routes by its own bound roles and never reads plan edges, so
// the edge that closes the repair loop has no meaning there.
@(private)
pj_object :: proc(d: []u8, at: int, out: ^[dynamic]u8, level: int, repair: string) -> (end: int, ok: bool) {
 i := pj_ws(d, at)
 if i >= len(d) || d[i] != '{' {return}
 i += 1
 append(out, '{')
 first := true
 for {
  i = pj_ws(d, i)
  if i >= len(d) {return}
  if d[i] == '}' {
   i += 1
   break
  }
  if d[i] == ',' {
   i += 1
   continue
  }
  if d[i] != '"' {return}
  key_start := i
  key_end, key_ok := pj_string_end(d, i)
  if !key_ok {return}
  key := string(d[key_start + 1:key_end - 1])
  i = pj_ws(d, key_end)
  if i >= len(d) || d[i] != ':' {return}
  i = pj_ws(d, i + 1)
  if i >= len(d) {return}
  if (level == 0 && key == "maxIssues") || (level == 1 && key == "input") {
   e, skipped := pj_skip(d, i)
   if !skipped {return}
   i = e
   continue
  }
  if !first {append(out, ',')}
  first = false
  if level == 0 && key == "format" {
   // The journal compiles the closed flowrun format. Admission already
   // accepted either spelling of the same graph, so only the name changes.
   e, skipped := pj_skip(d, i)
   if !skipped {return}
   append(out, ..d[key_start:i])
   append(out, `"noko-local-v1"`)
   i = e
   continue
  }
  append(out, ..d[key_start:i])
  if level == 0 && key == "steps" {
   if d[i] != '[' {return}
   append(out, '[')
   i += 1
   step_first := true
   for {
    i = pj_ws(d, i)
    if i >= len(d) {return}
    if d[i] == ']' {
     i += 1
     break
    }
    if d[i] == ',' {
     i += 1
     continue
    }
    if !step_first {append(out, ',')}
    step_first = false
    e, stepped := pj_object(d, i, out, 1, repair)
    if !stepped {return}
    i = e
   }
   append(out, ']')
  } else if level == 0 && key == "transitions" {
   if d[i] != '[' {return}
   append(out, '[')
   i += 1
   edge_first := true
   for {
    i = pj_ws(d, i)
    if i >= len(d) {return}
    if d[i] == ']' {
     i += 1
     break
    }
    if d[i] == ',' {
     i += 1
     continue
    }
    e, skipped := pj_skip(d, i)
    if !skipped {return}
    if pj_from_step(d, i) != repair {
     if !edge_first {append(out, ',')}
     edge_first = false
     append(out, ..d[i:e])
    }
    i = e
   }
   append(out, ']')
  } else {
   e, skipped := pj_skip(d, i)
   if !skipped {return}
   append(out, ..d[i:e])
   i = e
  }
 }
 append(out, '}')
 return i, true
}

// Caller owns the result. False when the bytes are not the admitted shape.
@(private)
persist_flowrun_view :: proc(src: []u8, repair: string, a: mem.Allocator) -> (view: []u8, ok: bool) {
 out := make([dynamic]u8, 0, len(src) + 1, a)
 end, parsed := pj_object(src, 0, &out, 0, repair)
 if !parsed || pj_ws(src, end) != len(src) || len(out) == 0 {
  delete(out)
  return
 }
 return out[:], true
}

@(private)
persist_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
 src := (^Persist_Source)(ctx)
 if src == nil || len(src.bytes) == 0 {return fr.Snapshot{status = .Io}}
 backing, err := make([]u8, len(src.bytes), a)
 if err != nil {return fr.Snapshot{status = .Out_Of_Memory}}
 copy(backing, src.bytes)
 return fr.Snapshot{status = .Ok, bytes = backing, backing = backing}
}

// ---- Driver adapter ---------------------------------------------------------

@(private)
persist_now :: proc(ctx: rawptr) -> u64 {
 p := (^Persist_Driver)(ctx)
 return p.inner.now_ms(p.inner.ctx)
}

@(private)
persist_cancelled :: proc(ctx: rawptr) -> bool {
 p := (^Persist_Driver)(ctx)
 return p.inner.cancelled(p.inner.ctx)
}

@(private)
persist_lease :: proc(ctx: rawptr, grant: fr.Grant, device, inode: u64) -> bool {
 p := (^Persist_Driver)(ctx)
 return p.inner.lease(p.inner.ctx, grant, device, inode)
}

@(private)
persist_start :: proc(ctx: rawptr, job: ^rhost.Review_Job) -> bool {
 p := (^Persist_Driver)(ctx)
 if job == nil {return false}
 p.job = local.Review_Job{grant = job.grant, id = job.id, input = job.input, deadline_ms = job.deadline_ms}
 if !p.inner.start(p.inner.ctx, &p.job) {
  p.job = {}
  return false
 }
 return true
}

@(private)
persist_poll :: proc(ctx: rawptr, job: ^rhost.Review_Job) -> bool {
 p := (^Persist_Driver)(ctx)
 return p.inner.poll(p.inner.ctx, &p.job)
}

@(private)
persist_stop :: proc(ctx: rawptr, job: ^rhost.Review_Job) {
 p := (^Persist_Driver)(ctx)
 p.inner.stop(p.inner.ctx, &p.job)
}

@(private)
persist_join :: proc(ctx: rawptr, job: ^rhost.Review_Job) -> rhost.Review_Completion {
 p := (^Persist_Driver)(ctx)
 done := p.inner.join(p.inner.ctx, &p.job)
 p.job = {}
 result := rhost.Review_Completion{id = done.id, status = done.status, verdict = done.verdict, n = done.n, bytes = done.bytes}
 mem.zero_explicit(&done, size_of(done))
 return result
}

@(private)
persist_wait :: proc(ctx: rawptr, ms: u64) {
 p := (^Persist_Driver)(ctx)
 p.inner.wait(p.inner.ctx, ms)
}

@(private)
persist_driver :: proc(p: ^Persist_Driver) -> rhost.Review_Driver {
 return rhost.Review_Driver{
  ctx = p, device = p.inner.device, inode = p.inner.inode,
  now_ms = persist_now, cancelled = persist_cancelled, lease = persist_lease,
  start = persist_start, poll = persist_poll, stop = persist_stop,
  join = persist_join, wait = persist_wait,
 }
}

// ---- Report -----------------------------------------------------------------

// Exhaustive enum keyed tables. A new variant fails to compile until named.
@(private)
PERSIST_CAUSES := [rs.Cause]string {
 .None = "none", .Succeeded = "succeeded", .Failed = "failed", .Step_Limit = "step_limit",
 .Timeout = "timeout", .Cancelled = "cancelled", .Stalled = "stalled", .Ambiguous = "ambiguous",
 .Exhausted = "exhausted", .Internal = "internal", .Out_Of_Memory = "out_of_memory",
}

@(private)
PERSIST_STOPS := [rs.Review_Stop]string{.None = "none", .Cap = "cap", .Repeat = "repeat", .Tree_Changed = "tree_changed"}

@(private)
PERSIST_ROLES := [fr.Review_Role]string{.Verify = "verify", .Review = "review", .Repair = "repair", .Accept = "accept"}

@(private)
persist_summary ::proc(result: rhost.Review_Result) -> string {
 cause := "none"
 if result.has_terminal {cause = PERSIST_CAUSES[result.terminal.cause]}
 view := result.view
 stop := "none"
 if result.has_view {stop = PERSIST_STOPS[view.stop]}
 pending := "null"
 // An exhausted budget leaves the gated role unrun, so it stays visible.
 open := !result.has_terminal || cause == "step_limit"
 if result.has_view && open {
  pending = fmt.tprintf("\"%s\"", PERSIST_ROLES[view.pending])
 }
 return fmt.tprintf(
  "%s\"accepted\":%v,\"cause\":\"%s\",\"stop\":\"%s\",\"used\":%d,\"revision\":%d,\"runId\":%d,\"content\":%d,\"claim\":%d,\"visits\":%d,\"streak\":%d,\"verified\":%v,\"approved\":%v,\"pending\":%s%s%s\n",
  "{", result.accepted, cause, stop, view.used, result.revision, result.identity.run_id,
  view.content, view.claim, view.visits, view.streak, view.verified, view.approved, pending,
  persist_target_fields(result), "}",
 )
}

// Typed runs add the active gate, both histories and the replan request of a
// convergence stop. Legacy output is unchanged.
@(private)
persist_target_fields :: proc(result: rhost.Review_Result) -> string {
 view := result.view
 if view.target == .Invalid {return ""}
 return fmt.tprintf(
  ",\"target\":\"%s\",\"design\":[%d,%d],\"implementation\":[%d,%d],\"replan\":%v",
  rp.target_name(view.target), view.design_visits, view.design_streak,
  view.implementation_visits, view.implementation_streak, view.stop == .Cap || view.stop == .Repeat,
 )
}

// Pause and Skip extend the summary with the committed action and, while the
// run is open, the head that a later Skip must name. Cap only indicates that
// the plan needs replanning. Nothing replans or launches here.
@(private)
persist_action_summary :: proc(result: rhost.Review_Result) -> string {
 actions := [rhost.Review_Action_Outcome]string{.None = "none", .Paused = "paused", .Skipped = "skipped", .Cap = "cap", .Stopped = "stopped"}
 base := persist_summary(result)
 head := "null"
 if result.outcome == .Paused || result.outcome == .Skipped {
  digest := result.digest
  text: [64]u8
  hexes := "0123456789abcdef"
  for b, i in digest {
   text[2*i] = hexes[b >> 4]
   text[2*i+1] = hexes[b & 15]
  }
  head = fmt.tprintf("\"%s\"", string(text[:]))
 }
 // A typed base line already carries replan, which also covers a repeat stop.
 replan := ""
 if result.view.target == .Invalid {replan = fmt.tprintf(",\"replan\":%v", result.outcome == .Cap)}
 // The base line ends with a closing brace and a newline.
 return fmt.tprintf(
  "%s,\"action\":\"%s\"%s,\"head\":%s%s\n",
  base[:len(base) - 2], actions[result.outcome], replan, head, "}",
 )
}

// ---- Entry ------------------------------------------------------------------

// Native entry with caller supplied evidence hooks. Only the private process
// harness under planhost/tests/persist calls it. The production command goes
// through review_main and review_trusted_hooks. The consumer check keeps
// odin/cmd away from this name.
review_persist_native :: proc(tail: []string, hooks: rhost.Review_Hooks) -> int {
 ignore_sigpipe()
 d := Darwin_Ctx{a = context.allocator}
 return review_persist_main(darwin_host(&d), tail, hooks)
}

// Hooks are the trusted local evidence. Production passes review_trusted_hooks.
review_persist_main :: proc(h: Host, tail: []string, hooks: rhost.Review_Hooks) -> int {
 args, parsed := persist_parse(tail)
 if !parsed {return review_usage(h)}
 ids: [4]string
 given: ph.Input_Set
 req, suffix_ok := review_suffix(args.suffix, &ids, &given)
 // The durable route has no input pins. Refuse before any plan, store or lease.
 if !suffix_ok || given.n_pairs != 0 || given.n_dependencies != 0 {return review_usage(h)}
 a := context.allocator

 // The verifier contract is read and checked before any plan, store or lease.
 contract_bytes, read_ok := persist_read_file(args.contract_path, a)
 if !read_ok {return workflow_line(h, "contract-unreadable", 1)}
 contract, cerr := rp.parse_contract(contract_bytes, a)
 delete(contract_bytes, a)
 if cerr != .None {return workflow_line(h, rp.contract_cause(cerr), 1)}
 defer rp.contract_destroy(&contract)

 // The plan is read once and admitted exactly as the legacy route does.
 snap := h.snapshot_strict(h.ctx, req.path, a)
 if snap.status != .Ok {return snap_fail_run(h, snap.status, true)}
 defer wipe_snapshot(snap, a)
 caps := ph.local_caps(true)
 plan, diag := ph.open(snap.bytes, nil, caps, a)
 if diag.code != .None {return strict_line(h, diag)}
 defer fp.release(&plan)
 roles: [4]fp.Step_Index
 for id, j in ids {
  idx, found := fp.find_step(&plan, id)
  if !found {return workflow_line(h, "invalid_plan", 1)}
  roles[j] = idx
 }
 if !local.review_shape_valid(&plan, roles) {return workflow_line(h, "invalid_plan", 1)}
 // The controller has no field for a level: a stated one is refused before the
 // view, the lease or the store exists.
 if r := local.review_access_refusal(&plan); r.refused {return access_line(h, r)}

 // The journal runs on the flowrun compile of the same bytes. Each role must
 // name the same step there or the plan is rejected.
 view, view_ok := persist_flowrun_view(snap.bytes, ids[2], a)
 if !view_ok {return workflow_line(h, "invalid_plan", 1)}
 defer delete(view, a)
 run_plan, code := fr.plan_compile(view, a)
 if code != .None {return workflow_line(h, fr.code_text(code), 1)}
 defer fr.plan_release(&run_plan)
 steps: [4]u32
 for role, j in roles {
  steps[j] = u32(role)
  if int(steps[j]) >= run_plan.n_steps || fr.plan_step_id(run_plan, steps[j]) != ids[j] {
   return workflow_line(h, "invalid_plan", 1)
  }
 }

 // The lease owns the process signal scope through every worker join.
 lease: Review_Host
 if !review_host_open(&lease, req.grant, a) {return workflow_line(h, "io", 1)}
 defer review_host_close(&lease)
 adapter := Persist_Driver{inner = review_host_driver(&lease)}

 request := rhost.Review_Request{
  root = args.root, run_id = args.run_id, resume = args.resume, steps = steps,
  contract = contract.digest, grant = req.grant, target = args.target,
  action = args.action, head = args.head,
 }
 // The flowrun view drops root maxIssues and step input. The stored contract
 // binding therefore also covers the exact admitted plan bytes, so a resume with
 // a changed limit or input is an identity mismatch.
 {
  bind: sha2.Context_256
  sha2.init_256(&bind)
  tag := "noko-review-bind-1"
  sha2.update(&bind, transmute([]u8)tag)
  sha2.update(&bind, contract.digest[:])
  sha2.update(&bind, snap.bytes)
  sha2.final(&bind, request.contract[:])
 }
 // Only the production hooks take this state. Their identity is fixed in code.
 // Admission checks the scope and every contract pin before the store opens.
 live := hooks
 state := Trusted_State{
  work = req.grant.working_dir, home = req.grant.home, store = args.root, contract = &contract,
  bind = request.contract, cancelled = persist_cancelled, cancel_ctx = &adapter, a = a,
 }
 if live.tree == review_trusted_tree {
  live.ctx = &state
  if cause := trusted_admit(&state); cause != "" {return workflow_line(h, cause, 1)}
 }
 if args.resume {
  sum: sha2.Context_256
  sha2.init_256(&sum)
  sha2.update(&sum, view)
  sha2.final(&sum, request.definition[:])
 } else {
  request.file, request.max_steps, request.deadline_ms = req.path, req.max_steps, req.deadline_ms
 }
 source := Persist_Source{bytes = view}
 platform := rhost.review_native_platform()
 platform.ctx, platform.snapshot = &source, persist_snapshot

 out: rhost.Report
 result: rhost.Review_Result
 status := rhost.review_execute(request, live,persist_driver(&adapter), platform, a, &out, &result)
 // A committed fact is never undone by an output failure.
 if out.kind == .Error {
  if !rhost.review_write_error(&out, platform) {return 1}
  return status
 }
 summary := persist_summary(result) if args.action == .Drive else persist_action_summary(result)
 if !write_all(h, .Out, summary) {return 1}
 return status
}
