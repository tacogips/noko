package runhost

// Owner side of `noko workflow serve --control`. A guarded call runs the same
// reopen path as the CLI verbs cancel, resume and continue with four extra
// owner-side checks, all made under the exclusive store token and before the
// first effect.
//
//   1. owner.lock must already exist. Ordinary acquisition could create it, and
//      a guarded call never creates anything.
//   2. A busy owner is unavailable. The busy cancel marker path is bypassed.
//   3. The head must be nonterminal, its confirmed receipt must be the exact
//      bytes of this head, and the checked revision must match. Continue
//      compares the full pending question key and revision instead.
//   4. The host admit callback is asked once after validation and grant checks,
//      immediately before the first effect or the parked redisplay.
//
// After the work the final view is confirmed against the published receipt
// while the owner is still held. A mismatch is an error, never a success.
// CLI callers pass no guard and see no behavior change.

import rs "../runstate"
import "core:mem"
import "core:sys/posix"

Control_Admit_Proc :: #type proc(ctx: rawptr) -> bool

// The guard borrows its callback context for one synchronous call.
Control_Guard :: struct {
	op:           Operation, // Cancel, Resume or Continue
	revision:     u64, // the checked revision R
	root_device, root_inode: u64, // optional exact identity for a composed owner
	admit:        Control_Admit_Proc,
	admit_ctx:    rawptr,
	owner_checks: int, // owner-side validations reached
	admissions:   int, // admit callbacks that said yes
}

Control_Outcome :: enum u8 {
	Confirmed, // durable state confirmed at Control_Result.revision
	Refused, // denied or stale, nothing was changed
	Unavailable, // busy or missing owner, nothing was changed
	Failed, // anything else, durable state must be inspected
}

Control_Result :: struct {
	outcome:  Control_Outcome,
	revision: u64,
	terminal: bool,
}

// Build the typed request from validated launch operands through the CLI
// parser, so no second grammar exists. run_id, revision and question borrow
// argv. grant holds the complete resume grant tokens, if any.
control_request :: proc(op: Operation, run_id, root, revision, question: string, grant: []string) -> (Request, bool) {
	r, r_ok := canonical_run_id(revision)
	if !r_ok || r > rs.MAX_REVISION { return {}, false }
	tail: [MAX_CONTINUE_TAIL]string
	n := 0
	put :: proc(tail: ^[MAX_CONTINUE_TAIL]string, n: ^int, s: string) -> bool {
		if n^ >= len(tail) { return false }
		tail[n^] = s
		n^ += 1
		return true
	}
	ok := put(&tail, &n, "--store") && put(&tail, &n, root) && put(&tail, &n, "--run-id") && put(&tail, &n, run_id)
	verb: string
	switch op {
	case .Cancel:
		verb = "cancel"
		if len(grant) != 0 { return {}, false }
	case .Resume:
		verb = "resume"
	case .Continue:
		verb = "continue"
		if len(grant) == 0 { return {}, false }
		ok = ok && put(&tail, &n, "--question-id") && put(&tail, &n, question) && put(&tail, &n, "--if-revision") &&
			put(&tail, &n, revision) && put(&tail, &n, "--answer") && put(&tail, &n, "true")
	case .Run, .Status, .Model_Inspect, .Model_Set, .Reconcile:
		return {}, false
	}
	if !ok { return {}, false }
	for tok in grant {
		if !put(&tail, &n, tok) { return {}, false }
	}
	req, kind := parse_request(verb, tail[:n])
	if kind != .Ok { return {}, false }
	return req, true
}

// The native Darwin platform with the host's own cancellation state. The control
// host owns the process signal handlers, so arm and disarm are the host's and no
// competing handler is installed. ctx is borrowed for one synchronous call.
native_control_platform :: proc(signalled: proc(ctx: rawptr) -> bool, ctx: rawptr, arm: proc(ctx: rawptr) -> bool, disarm: proc(ctx: rawptr)) -> Platform {
	p := native_platform()
	p.ctx, p.signalled, p.arm, p.disarm = ctx, signalled, arm, disarm
	return p
}

// The one typed guarded entry beside `execute`. The answer of a continue is the
// request's own and is set by the caller after the operation was compiled.
control_execute :: proc(req: Request, guard: ^Control_Guard, platform: Platform, a: mem.Allocator) -> Control_Result {
	if guard == nil || guard.admit == nil || guard.revision == 0 || guard.revision > rs.MAX_REVISION || guard.op != req.op {
		return {outcome = .Failed}
	}
	if req.op != .Cancel && req.op != .Resume && req.op != .Continue { return {outcome = .Failed} }
	if req.op == .Continue && u64(req.if_revision) != guard.revision { return {outcome = .Refused} }
	out: Report
	_ = execute_with(req, platform, a, &out, guard)
	return control_result(&out)
}

@(private)
control_result :: proc(out: ^Report) -> Control_Result {
	if out.kind == .View_Report {
		return {outcome = .Confirmed, revision = out.view.revision, terminal = out.view.has_terminal}
	}
	if out.kind != .Error { return {outcome = .Failed} }
	code := report_code(out)
	switch code {
	case "denied", "stale_question", "stale_control":
		return {outcome = .Refused}
	}
	if len(code) >= 4 && code[:4] == "busy" { return {outcome = .Unavailable} }
	if len(code) >= 7 && code[:7] == "missing" { return {outcome = .Unavailable} }
	return {outcome = .Failed}
}

// A guarded call never creates owner.lock.
@(private)
control_lock_exists :: proc(s: ^Session) -> bool {
	meta: posix.stat_t
	return sys_lstatat(posix.FD(s.root_fd), "owner.lock", &meta) == .OK
}

// True when the published receipt is byte for byte the confirmed receipt of the
// head this session holds. Nothing is written.
@(private)
control_receipt_exact :: proc(s: ^Session) -> bool {
	if s.head == nil || !s.owner_live { return false }
	data := Receipt_Data{binding = s.binding_bytes, revision = s.stamp.revision,
		chain = s.stamp.digest, run_id = s.head.header.identity.run_id, terminal = s.head.terminal}
	want, ok := encode_receipt(data)
	if !ok { return false }
	hold := Receipt_Hold{fd = -1}
	defer if hold.fd >= 0 { close_fd(hold.fd) }
	missing, reason := observe_receipt(s, &hold)
	return reason == .None && !missing && hold.bytes == want
}

// Owner-side validation of the bound operation at the exact current head.
@(private)
control_owner_check :: proc(s: ^Session) -> (code: string, ok: bool) {
	g := s.guard
	g.owner_checks += 1
	if (g.root_device != 0 || g.root_inode != 0) &&
	   (s.device != g.root_device || s.inode != g.root_inode) {return "stale_control", false}
	if s.head == nil || is_terminal(s) { return "stale_control", false }
	if !control_receipt_exact(s) { return "stale_control", false }
	switch g.op {
	case .Continue:
		if !question_matches(s) { return "stale_question", false }
	case .Cancel, .Resume:
		if s.stamp.revision != g.revision { return "stale_control", false }
	case .Run, .Status, .Model_Inspect, .Model_Set, .Reconcile:
		return "stale_control", false
	}
	return "", true
}

// The admission point after validation and before the first effect.
@(private)
control_admit :: proc(s: ^Session) -> bool {
	g := s.guard
	if g.admit == nil || !g.admit(g.admit_ctx) { return false }
	g.admissions += 1
	return true
}

// Confirm the reported view against the receipt and head still owned.
@(private)
control_confirm :: proc(s: ^Session, out: ^Report) {
	if out.kind != .View_Report { return }
	if s.head == nil || out.view.revision != s.stamp.revision || !control_receipt_exact(s) {
		report_error(out, "unconfirmed")
	}
}
