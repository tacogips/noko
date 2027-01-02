#+build darwin
package cli

import "core:fmt"
import "core:crypto"
import "core:math/rand"
import "core:strings"
import fp "../../flowplan"
import local "../../flowplan/local"
import fr "../../flowrun"
import ph ".."

REVIEW_HELP :: "usage: noko workflow review-run --verify ID --review ID --repair ID --accept ID --authorize-launch --review-driver ABS --workdir ABS --home ABS [--max-steps N] [--deadline-ms MS] [--param K=V ...] [--allow-dependency ID ...] FILE\n"

review_usage :: proc(h: Host) -> int {
 if !write_all(h, .Err, "noko: workflow: usage\n") {return 1}
 return 2
}

// Parse the shared role, grant and file suffix. False is usage and nothing has
// been opened. The legacy and the durable route share this exact parse.
@(private)
review_suffix :: proc(tail: []string, ids: ^[4]string, given: ^ph.Input_Set) -> (req: fr.Request, ok: bool) {
 seen: [4]bool
 args: [16]string
 n, i := 0, 0
 for i < len(tail) {
  t := tail[i]
  role := -1
  switch t {case "--verify": role=0; case "--review": role=1; case "--repair": role=2; case "--accept": role=3}
  if role >= 0 {
   if seen[role] || i+1 >= len(tail)-1 || !valid_file_arg(tail[i+1]) {return {}, false}
   seen[role]=true; ids[role]=tail[i+1]; i+=2; continue
  }
  if t == "--param" || t == "--allow-dependency" {
   // Pairs and permissions borrow argv until return. FILE stays last.
   if i+1 >= len(tail)-1 {return {}, false}
   value := tail[i+1]
   eq := strings.index_byte(value, '=')
   if t == "--allow-dependency" {
    if ph.input_add_dependency(given, value) != .None {return {}, false}
   } else if eq <= 0 || ph.input_add_binding(given, value[:eq], value[eq+1:]) != .None {
    return {}, false
   }
   i+=2; continue
  }
  if t == "--claude" || t == "--model" || t == "--file" || t == "--store" || t == "--skip" || t == "--help" || n >= len(args) {return {}, false}
  if t == "--review-driver" || t == "--workdir" || t == "--home" || t == "--max-steps" || t == "--deadline-ms" {
   if i+1 >= len(tail)-1 || n+2 > len(args) || !valid_file_arg(tail[i+1]) {return {}, false}
   args[n] = "--claude" if t == "--review-driver" else t
   args[n+1] = tail[i+1]
   n+=2; i+=2; continue
  }
  args[n] = t
  n+=1; i+=1
 }
 for s in seen {if !s {return {}, false}}
 decided, code := fr.decide(args[:n])
 if code != .None || !decided.has_grant || len(tail) == 0 || decided.path != tail[len(tail)-1] {return {}, false}
 return decided, true
}

review_main :: proc(tail: []string) -> int {
 ignore_sigpipe()
 d := Darwin_Ctx{a=context.allocator}
 h := darwin_host(&d)
 if len(tail) == 1 && tail[0] == "--help" {
  if !write_all(h, .Out, REVIEW_HELP) {return 1}; return 0
 }
 // Only a leading --store selects the durable route. Every other tail keeps
 // the exact legacy parse, help and diagnostics.
 if len(tail) > 0 && tail[0] == "--store" {return review_persist_main(h, tail, review_trusted_hooks())}
 ids: [4]string
 given: ph.Input_Set
 req, parsed := review_suffix(tail, &ids, &given)
 if !parsed {return review_usage(h)}
 snap := h.snapshot_strict(h.ctx, req.path, context.allocator)
 if snap.status != .Ok {return snap_fail_run(h, snap.status, true)}
 // Only this route adds Reviewer. Permissions come from this command line.
 inputs := ph.input_view(&given)
 caps := ph.review_caps()
 caps.dependencies = inputs.dependencies
 plan, diag := ph.open_inputs(snap.bytes, inputs, caps, context.allocator)
 wipe_snapshot(snap, context.allocator)
 if diag.code != .None {return strict_line(h, diag)}
 defer fp.release(&plan)
 roles: [4]fp.Step_Index
 for id, j in ids {
  idx, found := fp.find_step(&plan, id)
  if !found {return workflow_line(h, "invalid_plan", 1)}
  roles[j] = idx
 }
 if !local.review_shape_valid(&plan, roles) {return workflow_line(h, "invalid_plan", 1)}
 if r := local.review_access_refusal(&plan); r.refused {return access_line(h, r)}
 // The lease owns the process signal scope through every worker join.
 rh: Review_Host
 if !review_host_open(&rh, req.grant, context.allocator) {return workflow_line(h, "io", 1)}
 defer review_host_close(&rh)
 // A fresh attempt must not match a saved frame from a previous CLI process
 // on the same directory and revision, even at the same ticket serial.
 run_id := rand.uint64(crypto.random_generator())
 if run_id == 0 {return workflow_line(h, "io", 1)}
 cfg := fr.Run_Config{run_id=run_id, max_steps=req.max_steps, deadline_ms=req.deadline_ms, grant=&req.grant}
 handle, err := local.review_begin(&plan, roles, caps, cfg, review_host_driver(&rh), context.allocator)
 if err.code != .None {return strict_line(h, err)}
 defer local.review_release(handle)
 report := local.review_advance(handle, fr.MAX_BUDGET)
 causes := [11]string{"none", "paused", "convergence", "succeeded", "failed", "step_limit", "timeout", "cancelled", "denied", "internal", "out_of_memory"}
 names := [4]string{"verify", "review", "repair", "accept"}
 pending := "null"
 if report.has_pending {pending = fmt.tprintf("\"%s\"", names[int(report.pending)])}
 out := fmt.tprintf("%s\"accepted\":%v,\"cause\":\"%s\",\"used\":%d,\"charges\":%d,\"revision\":%d,\"runId\":%d,\"pending\":%s%s\n", "{", report.accepted, causes[int(report.cause)], report.used, report.charges, report.revision, report.run_id, pending, "}")
 if !write_all(h, .Out, out) {return 1}
 return 0 if report.cause == .Succeeded && report.accepted else 1
}
